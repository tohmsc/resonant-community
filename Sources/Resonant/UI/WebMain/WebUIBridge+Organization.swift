import Foundation
import SwiftData

struct MeetingFolderSnapshot: Equatable, Sendable {
    let id: String
    let folderID: String?
    let people: [MeetingPerson]
}

/// Files a meeting into a folder. Real implementation writes
/// `MeetingEntry.folderID` and saves, like the Meetings tab does; tests use an
/// in-memory one.
@MainActor
protocol MeetingFolderAssigning: AnyObject {
    func folderID(forMeeting meetingID: String) throws -> String?
    func assign(folderID: String?, toMeeting meetingID: String) throws
    func clearFolderAssignments(
        folderID: String,
        beforeClear: (_ meetingIDs: [String]) throws -> Void
    ) throws -> [String]
    func allMeetingSnapshots() throws -> [MeetingFolderSnapshot]
    func batchAssign(_ assignments: [(meetingID: String, folderID: String?)]) throws
}

extension MeetingFolderAssigning {
    func allMeetingSnapshots() throws -> [MeetingFolderSnapshot] { [] }

    func batchAssign(_ assignments: [(meetingID: String, folderID: String?)]) throws {
        for (meetingID, folderID) in assignments {
            try assign(folderID: folderID, toMeeting: meetingID)
        }
    }
}

@MainActor
final class DataStoreMeetingFolderAssigner: MeetingFolderAssigning {
    private let dataStore: DataStore
    private let meetingFolderStore: MeetingFolderStore
    private let onMeetingsChanged: (([UUID]) -> Void)?
    /// Offline-sync device ID stamped on every folder change so it wins last-write-wins
    /// against the paired iPhone's copy. `nil` (tests) leaves sync metadata untouched.
    private let localDeviceID: () -> String?

    init(
        dataStore: DataStore,
        meetingFolderStore: MeetingFolderStore,
        localDeviceID: @escaping () -> String? = { nil },
        onMeetingsChanged: (([UUID]) -> Void)? = nil
    ) {
        self.dataStore = dataStore
        self.meetingFolderStore = meetingFolderStore
        self.localDeviceID = localDeviceID
        self.onMeetingsChanged = onMeetingsChanged
    }

    convenience init(appState: AppState) {
        self.init(
            dataStore: appState.dataStore,
            meetingFolderStore: appState.meetingFolderStore,
            localDeviceID: { [weak appState] in appState?.localMeetingSyncManager.resolvedOrCachedLocalDeviceID },
            onMeetingsChanged: { [weak appState] ids in
                guard let appState else { return }
                let feedManager = appState.feedManager
                let loadedIDs = Set(feedManager.items.map(\.id))
                var needsReload = false
                for id in ids {
                    if loadedIDs.contains(id), let meeting = appState.dataStore.meetingEntry(id: id) {
                        feedManager.refreshMeeting(meeting)
                    } else {
                        needsReload = true
                    }
                    appState.appleNotesSyncManager.scheduleAutoSync(for: id)
                }
                if needsReload {
                    Task { await feedManager.reload() }
                }
            }
        )
    }

    func folderID(forMeeting meetingID: String) throws -> String? {
        guard let uuid = UUID(uuidString: meetingID) else { throw OrganizationError.notAMeeting }
        var descriptor = FetchDescriptor<MeetingEntry>(predicate: #Predicate { $0.id == uuid })
        descriptor.fetchLimit = 1
        let matching: [MeetingEntry]
        do {
            matching = try dataStore.fetchThrowing(descriptor)
        } catch {
            throw OrganizationError.saveFailed
        }
        guard let meeting = matching.first, meeting.syncDeletedAt == nil else {
            throw OrganizationError.notAMeeting
        }
        return meeting.folderID
    }

    func assign(folderID: String?, toMeeting meetingID: String) throws {
        guard let uuid = UUID(uuidString: meetingID) else { throw OrganizationError.notAMeeting }
        var descriptor = FetchDescriptor<MeetingEntry>(predicate: #Predicate { $0.id == uuid })
        descriptor.fetchLimit = 1
        let matching: [MeetingEntry]
        do {
            matching = try dataStore.fetchThrowing(descriptor)
        } catch {
            throw OrganizationError.saveFailed
        }
        guard let meeting = matching.first else { throw OrganizationError.notAMeeting }
        let previous = meeting.folderID
        let previousUpdatedAt = meeting.syncUpdatedAt
        let previousSourceDeviceID = meeting.sourceDeviceID
        meetingFolderStore.assign(folderID: folderID, to: meeting)
        meeting.syncUpdatedAt = Date()
        if let deviceID = localDeviceID() {
            meeting.sourceDeviceID = deviceID
        }
        guard dataStore.saveChanges() else {
            meeting.folderID = previous // don't leave an unsaved change in the context
            meeting.syncUpdatedAt = previousUpdatedAt
            meeting.sourceDeviceID = previousSourceDeviceID
            throw OrganizationError.saveFailed
        }
        onMeetingsChanged?([uuid])
    }

    func clearFolderAssignments(
        folderID: String,
        beforeClear: (_ meetingIDs: [String]) throws -> Void
    ) throws -> [String] {
        let targetFolderID: String? = folderID
        let descriptor = FetchDescriptor<MeetingEntry>(predicate: #Predicate<MeetingEntry> { $0.folderID == targetFolderID })
        let matching: [MeetingEntry]
        do {
            matching = try dataStore.fetchThrowing(descriptor)
        } catch {
            throw OrganizationError.saveFailed
        }
        let matchingIDs = matching.map { $0.id.uuidString }
        try beforeClear(matchingIDs)
        guard !matching.isEmpty else { return [] }
        let previousMetadata = matching.map { ($0, $0.syncUpdatedAt, $0.sourceDeviceID) }
        let deviceID = localDeviceID()
        let now = Date()
        for meeting in matching {
            meetingFolderStore.assign(folderID: nil, to: meeting)
            meeting.syncUpdatedAt = now
            if let deviceID {
                meeting.sourceDeviceID = deviceID
            }
        }
        guard dataStore.saveChanges() else {
            for (meeting, previousUpdatedAt, previousSourceDeviceID) in previousMetadata {
                meeting.folderID = folderID
                meeting.syncUpdatedAt = previousUpdatedAt
                meeting.sourceDeviceID = previousSourceDeviceID
            }
            throw OrganizationError.saveFailed
        }
        onMeetingsChanged?(matching.map(\.id))
        return matchingIDs
    }

    func allMeetingSnapshots() throws -> [MeetingFolderSnapshot] {
        let descriptor = FetchDescriptor<MeetingEntry>()
        let meetings: [MeetingEntry]
        do {
            meetings = try dataStore.fetchThrowing(descriptor)
        } catch {
            throw OrganizationError.saveFailed
        }
        return meetings
            .filter { $0.activeJSONLPath == nil && $0.syncDeletedAt == nil }
            .map {
                MeetingFolderSnapshot(
                    id: $0.id.uuidString,
                    folderID: $0.folderID,
                    people: MeetingPerson.pair(names: $0.attendeeNames, emails: $0.attendeeEmails)
                )
            }
    }

    func batchAssign(_ assignments: [(meetingID: String, folderID: String?)]) throws {
        guard !assignments.isEmpty else { return }
        let descriptor = FetchDescriptor<MeetingEntry>()
        let meetings: [MeetingEntry]
        do {
            meetings = try dataStore.fetchThrowing(descriptor)
        } catch {
            throw OrganizationError.saveFailed
        }
        var byID: [String: MeetingEntry] = [:]
        byID.reserveCapacity(meetings.count)
        for meeting in meetings {
            byID[meeting.id.uuidString.lowercased()] = meeting
        }
        var previousMetadata: [(meeting: MeetingEntry, folderID: String?, updatedAt: Date?, sourceDeviceID: String?)] = []
        var changedUUIDs: [UUID] = []
        let deviceID = localDeviceID()
        let now = Date()
        for (rawID, targetFolderID) in assignments {
            let key = rawID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard let meeting = byID[key],
                  meeting.syncDeletedAt == nil,
                  meeting.activeJSONLPath == nil,
                  meeting.folderID != targetFolderID else { continue }
            previousMetadata.append((meeting, meeting.folderID, meeting.syncUpdatedAt, meeting.sourceDeviceID))
            meetingFolderStore.assign(folderID: targetFolderID, to: meeting)
            if let deviceID {
                meeting.syncUpdatedAt = now
                meeting.sourceDeviceID = deviceID
            }
            changedUUIDs.append(meeting.id)
        }
        guard !changedUUIDs.isEmpty else { return }
        guard dataStore.saveChanges() else {
            for item in previousMetadata {
                item.meeting.folderID = item.folderID
                item.meeting.syncUpdatedAt = item.updatedAt
                item.meeting.sourceDeviceID = item.sourceDeviceID
            }
            throw OrganizationError.saveFailed
        }
        onMeetingsChanged?(changedUUIDs)
    }
}

enum OrganizationError: LocalizedError, Equatable {
    case emptyName
    case duplicateName(String)
    case unknownFolder
    case notAMeeting
    case saveFailed
    case rollbackFailed(String)
    case invalidRule
    case domainAddError(String)
    case invalidSidebarOrder
    case unknownTag

    var errorDescription: String? {
        switch self {
        case .emptyName: "Give the project a name."
        case .duplicateName(let name): "A project called “\(name)” already exists."
        case .unknownFolder: "That project no longer exists."
        case .notAMeeting: "Only meetings go in projects. Use tags for memos and dictations."
        case .saveFailed: "Couldn’t save that change. Try again."
        case .rollbackFailed(let details): "Couldn’t save that change or undo partial updates (\(details)). Restart Resonant to reload saved state."
        case .invalidRule: "Choose a project and enter what to match."
        case .domainAddError(let message): message
        case .invalidSidebarOrder: "Couldn’t update sidebar order."
        case .unknownTag: "That tag is no longer used."
        }
    }
}

extension WebUIBridge {

    struct FolderSummary: Encodable, Equatable {
        let id: String
        let name: String
        let count: Int
        let builtIn: Bool
        var origin: String = "user"
        var emoji: String? = nil
        var lastAt: String? = nil
    }

    struct ProjectTemplateSummary: Encodable, Equatable {
        let id: String
        let name: String
        let hint: String
        var suggestedKeywords: [String] = []
    }

    struct FilingRuleDTO: Encodable, Equatable {
        let id: String
        let folderId: String
        let kind: String
        let value: String
    }

    struct RuleOfferDTO: Encodable, Equatable {
        let folderId: String
        let folderName: String
        let unfiledCount: Int
    }

    struct CompanyLinkSuggestionDTO: Encodable, Equatable {
        let email: String
        let name: String
        let count: Int
        let reason: String
    }

    struct PersonSummary: Encodable, Equatable {
        let key: String
        let name: String
        let email: String?
        let domain: String?
        var emails: [String] = []
        var aliasKeys: [String] = []
        var companyId: String? = nil
        var companyName: String? = nil
        var viaLink: Bool = false
        var isSelf: Bool = false
        let count: Int
        let lastAt: String
        var mergeSuggestion: VoiceMergeSuggestionDTO? = nil
    }

    struct CompanyMemberSummary: Encodable, Equatable {
        let key: String
        let name: String
        let email: String?
        let domain: String?
        var viaLink: Bool = false
        let count: Int
    }

    /// A company you meet with, from attendees' email domains and explicit
    /// cross-domain links. Acts as an automatic collection of meetings.
    struct CompanySummary: Encodable, Equatable {
        var id: String = ""
        let domain: String
        var domains: [String] = []
        let name: String
        /// Meetings with anyone at this company.
        let count: Int
        /// Distinct people at this company across those meetings.
        let people: Int
        var members: [CompanyMemberSummary] = []
        let lastAt: String
        var ruleOffer: RuleOfferDTO? = nil
        var linkSuggestion: CompanyLinkSuggestionDTO? = nil
    }

    struct TagSummary: Encodable, Equatable {
        let name: String
        let count: Int
        var lastAt: String? = nil
    }

    private static func compareName(_ lhs: String, _ rhs: String) -> ComparisonResult {
        let result = lhs.localizedCaseInsensitiveCompare(rhs)
        if result != .orderedSame { return result }
        if lhs == rhs { return .orderedSame }
        return lhs < rhs ? .orderedAscending : .orderedDescending
    }

    private static func compareRecent(_ lhs: String?, _ rhs: String?) -> ComparisonResult {
        let a = lhs ?? ""
        let b = rhs ?? ""
        if a == b { return .orderedSame }
        if a.isEmpty { return .orderedDescending }
        if b.isEmpty { return .orderedAscending }
        return a > b ? .orderedAscending : .orderedDescending
    }

    static func sortSidebarItems<T>(
        _ items: [T],
        mode: SidebarSortMode,
        customOrder: [String],
        limit: Int? = nil,
        key: (T) -> String,
        name: (T) -> String,
        count: (T) -> Int,
        lastAt: (T) -> String?
    ) -> [T] {
        func byAZ(_ a: T, _ b: T) -> Bool {
            let nameOrder = compareName(name(a), name(b))
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            let recentOrder = compareRecent(lastAt(a), lastAt(b))
            if recentOrder != .orderedSame { return recentOrder == .orderedAscending }
            if count(a) != count(b) { return count(a) > count(b) }
            return key(a) < key(b)
        }

        func byRecent(_ a: T, _ b: T) -> Bool {
            let recentOrder = compareRecent(lastAt(a), lastAt(b))
            if recentOrder != .orderedSame { return recentOrder == .orderedAscending }
            if count(a) != count(b) { return count(a) > count(b) }
            let nameOrder = compareName(name(a), name(b))
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return key(a) < key(b)
        }

        func byCount(_ a: T, _ b: T) -> Bool {
            if count(a) != count(b) { return count(a) > count(b) }
            let recentOrder = compareRecent(lastAt(a), lastAt(b))
            if recentOrder != .orderedSame { return recentOrder == .orderedAscending }
            let nameOrder = compareName(name(a), name(b))
            if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
            return key(a) < key(b)
        }

        switch mode {
        case .count:
            let sorted = items.sorted(by: byCount)
            return limit.map { Array(sorted.prefix($0)) } ?? sorted
        case .recent:
            let sorted = items.sorted(by: byRecent)
            return limit.map { Array(sorted.prefix($0)) } ?? sorted
        case .az:
            let candidates: [T]
            if let limit, items.count > limit {
                candidates = Array(items.sorted(by: byCount).prefix(limit))
            } else {
                candidates = items
            }
            return candidates.sorted(by: byAZ)
        case .custom:
            var rank: [String: Int] = [:]
            for (index, id) in customOrder.enumerated() where rank[id] == nil {
                rank[id] = index
            }
            let ordered = items.filter { rank[key($0)] != nil }.sorted { rank[key($0)]! < rank[key($1)]! }
            let remaining = items.filter { rank[key($0)] == nil }
            if let limit {
                let budget = max(0, limit - ordered.count)
                let extra = remaining.count > budget
                    ? Array(remaining.sorted(by: byCount).prefix(budget)).sorted(by: byAZ)
                    : remaining.sorted(by: byAZ)
                return Array((ordered + extra).prefix(limit))
            }
            return ordered + remaining.sorted(by: byAZ)
        }
    }

    /// Maps every displayable feed item ID to its ISO-8601 date before the
    /// home feed display limit trims older dictations/memos, so tag recency
    /// stays accurate across the full feed.
    static func itemDatesByID(from feed: [FeedItem]) -> [String: String] {
        var dates: [String: String] = [:]
        dates.reserveCapacity(feed.count)
        for item in feed {
            switch item.kind {
            case .dictation, .command, .meeting, .memo:
                dates[item.id.uuidString] = iso.string(from: item.date)
            case .achievement, .journal:
                continue
            }
        }
        return dates
    }

    private static func folderSummaries(
        for folders: [MeetingFolder],
        in meetings: [Item],
        rules: [OrganizationStore.FilingRule],
        orgStore: OrganizationStore
    ) -> [FolderSummary] {
        guard !folders.isEmpty else { return [] }

        var folderIndexByID: [String: Int] = [:]
        folderIndexByID.reserveCapacity(folders.count)
        for (idx, folder) in folders.enumerated() {
            folderIndexByID[folder.id] = idx
        }

        var folderIndicesByCompanyID: [String: [Int]] = [:]
        var folderIndicesByPersonKey: [String: [Int]] = [:]
        var folderIndicesBySeriesID: [String: [Int]] = [:]
        var titleNeedlesByFolder: [Int: [String]] = [:]

        func addIndex(_ idx: Int, forKey key: String, to map: inout [String: [Int]]) {
            if var list = map[key] {
                if !list.contains(idx) {
                    list.append(idx)
                    map[key] = list
                }
            } else {
                map[key] = [idx]
            }
        }

        for rule in rules {
            guard let folderIdx = folderIndexByID[rule.folderId] else { continue }
            let trimmed = rule.value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }
            let lower = trimmed.lowercased()
            switch rule.kind {
            case .company:
                addIndex(folderIdx, forKey: lower, to: &folderIndicesByCompanyID)
                if lower.hasPrefix("co_dom_") {
                    let bare = String(lower.dropFirst("co_dom_".count))
                    if !bare.isEmpty { addIndex(folderIdx, forKey: bare, to: &folderIndicesByCompanyID) }
                } else if lower.contains("."), !lower.hasPrefix("co_") {
                    let implicit = OrganizationStore.implicitCompanyID(forDomain: lower).lowercased()
                    addIndex(folderIdx, forKey: implicit, to: &folderIndicesByCompanyID)
                }
                if let record = orgStore.companyRecord(forIDOrDomain: trimmed) {
                    addIndex(folderIdx, forKey: record.id.lowercased(), to: &folderIndicesByCompanyID)
                    for rawDomain in record.domains {
                        let dl = rawDomain.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        guard !dl.isEmpty else { continue }
                        addIndex(folderIdx, forKey: dl, to: &folderIndicesByCompanyID)
                        let implicit = OrganizationStore.implicitCompanyID(forDomain: dl).lowercased()
                        addIndex(folderIdx, forKey: implicit, to: &folderIndicesByCompanyID)
                    }
                }
            case .person:
                addIndex(folderIdx, forKey: lower, to: &folderIndicesByPersonKey)
            case .series:
                addIndex(folderIdx, forKey: lower, to: &folderIndicesBySeriesID)
            case .titleContains:
                titleNeedlesByFolder[folderIdx, default: []].append(lower)
            }
        }

        let titleRuleFolders = titleNeedlesByFolder.map { (folderIndex: $0.key, needles: $0.value) }
        var counts = [Int](repeating: 0, count: folders.count)
        var lastAt = [String?](repeating: nil, count: folders.count)
        var seenGeneration = [Int](repeating: 0, count: folders.count)
        var generation = 0

        for item in meetings where item.kind == "meeting" {
            generation += 1
            let itemDate = item.date

            func recordMatch(_ idx: Int) {
                guard seenGeneration[idx] != generation else { return }
                seenGeneration[idx] = generation
                counts[idx] += 1
                if let existing = lastAt[idx] {
                    if itemDate > existing { lastAt[idx] = itemDate }
                } else {
                    lastAt[idx] = itemDate
                }
            }

            for fid in item.folderIds {
                if let idx = folderIndexByID[fid] { recordMatch(idx) }
            }

            if !folderIndicesByCompanyID.isEmpty {
                for rawCID in item.companyIds {
                    let cidLower = rawCID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    guard !cidLower.isEmpty else { continue }
                    if let indices = folderIndicesByCompanyID[cidLower] {
                        for idx in indices { recordMatch(idx) }
                    }
                    if cidLower.hasPrefix("co_dom_") {
                        let bare = String(cidLower.dropFirst("co_dom_".count))
                        if !bare.isEmpty, let indices = folderIndicesByCompanyID[bare] {
                            for idx in indices { recordMatch(idx) }
                        }
                    }
                }
            }

            if !folderIndicesByPersonKey.isEmpty {
                for person in item.people {
                    let key = person.key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !key.isEmpty {
                        if let indices = folderIndicesByPersonKey[key] {
                            for idx in indices { recordMatch(idx) }
                        }
                        let canonicalKey = orgStore.canonicalPersonKey(for: key)
                        if canonicalKey != key, let indices = folderIndicesByPersonKey[canonicalKey] {
                            for idx in indices { recordMatch(idx) }
                        }
                    }
                    if let email = OrganizationStore.normalizeEmail(person.email) {
                        if let indices = folderIndicesByPersonKey[email] {
                            for idx in indices { recordMatch(idx) }
                        }
                        let canonicalEmail = orgStore.canonicalPersonKey(for: email)
                        if canonicalEmail != email, let indices = folderIndicesByPersonKey[canonicalEmail] {
                            for idx in indices { recordMatch(idx) }
                        }
                    }
                }
            }

            if !folderIndicesBySeriesID.isEmpty,
               let series = item.calendarEventID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
               !series.isEmpty,
               let indices = folderIndicesBySeriesID[series] {
                for idx in indices { recordMatch(idx) }
            }

            if !titleRuleFolders.isEmpty && !item.title.isEmpty {
                let titleLower = item.title.lowercased()
                for entry in titleRuleFolders where seenGeneration[entry.folderIndex] != generation {
                    if entry.needles.contains(where: { titleLower.contains($0) }) {
                        recordMatch(entry.folderIndex)
                    }
                }
            }
        }

        return folders.enumerated().map { idx, folder in
            FolderSummary(
                id: folder.id,
                name: folder.name,
                count: counts[idx],
                builtIn: folder.isBuiltIn,
                origin: folder.origin,
                emoji: folder.emoji,
                lastAt: lastAt[idx]
            )
        }
    }

    /// Adds projects (main's MeetingFolderStore), templates, tags, rules,
    /// resolved companies, people, suggestions, and sidebar sort order to a snapshot.
    static func organize(
        _ snapshot: inout HomeSnapshot,
        folders: [MeetingFolder],
        tags: TagStore,
        userEmail: String?,
        detectedSelfEmails: Set<String> = [],
        orgStore: OrganizationStore? = nil,
        peopleLimit: Int = 500,
        companyLimit: Int? = nil,
        sidebarOrder: SidebarOrderSnapshot = .default,
        allItemDates: [String: String] = [:],
        personMergeSuggestionsByKey: [String: VoiceMergeSuggestionDTO] = [:]
    ) {
        let orgStore = orgStore ?? OrganizationStore(fileURL: nil)
        let meetingItems = snapshot.items.filter { $0.kind == "meeting" }
        let selfEmails = orgStore.effectiveSelfEmails(userEmail: userEmail, detectedEmails: detectedSelfEmails)
        let own = orgStore.effectiveOwnDomains(selfEmails: selfEmails, meetings: meetingItems.map(\.people))
        let companyByEmail = resolvedCompanyByEmail(in: meetingItems, selfEmails: selfEmails, ownDomains: own, orgStore: orgStore)
        let liveFolderIDs = Set(folders.map(\.id))

        var tagLastAt: [String: String] = [:]
        for (itemID, itemDate) in allItemDates {
            for tag in tags.tags(for: itemID) {
                if let prev = tagLastAt[tag] {
                    if itemDate > prev { tagLastAt[tag] = itemDate }
                } else {
                    tagLastAt[tag] = itemDate
                }
            }
        }
        for index in snapshot.items.indices {
            // Drop assignments to projects that were deleted.
            snapshot.items[index].folderIds = snapshot.items[index].folderIds.filter(liveFolderIDs.contains)
            snapshot.items[index].tags = tags.tags(for: snapshot.items[index].id)
            if snapshot.items[index].folderIds.isEmpty {
                snapshot.items[index].filedReason = nil
            } else {
                snapshot.items[index].filedReason = orgStore.state.filedByRuleMeetings[snapshot.items[index].id]
            }
            if snapshot.items[index].kind == "meeting" {
                var countsByCompany: [String: (company: OrganizationStore.ResolvedCompany, count: Int)] = [:]
                for p in snapshot.items[index].people {
                    guard !orgStore.isSelf(p, selfEmails: selfEmails) else { continue }
                    if let email = OrganizationStore.normalizeEmail(p.email), let co = companyByEmail[email] {
                        if var existing = countsByCompany[co.id] {
                            existing.count += 1
                            countsByCompany[co.id] = existing
                        } else {
                            countsByCompany[co.id] = (company: co, count: 1)
                        }
                    }
                }
                snapshot.items[index].companyIds = countsByCompany.values
                    .sorted { lhs, rhs in
                        if lhs.count != rhs.count { return lhs.count > rhs.count }
                        let nameOrder = compareName(lhs.company.name, rhs.company.name)
                        if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
                        return lhs.company.id < rhs.company.id
                    }
                    .map(\.company.id)
            }
            let itemDate = snapshot.items[index].date
            for tag in snapshot.items[index].tags {
                if let prev = tagLastAt[tag] {
                    if itemDate > prev { tagLastAt[tag] = itemDate }
                } else {
                    tagLastAt[tag] = itemDate
                }
            }
        }

        var organizedMeetings: [Item] = []
        organizedMeetings.reserveCapacity(meetingItems.count)
        var peopleByItem: [String: [MeetingPerson]] = [:]
        peopleByItem.reserveCapacity(meetingItems.count)
        var itemIDsByFolderID: [String: [String]] = [:]
        for item in snapshot.items where item.kind == "meeting" {
            organizedMeetings.append(item)
            peopleByItem[item.id] = item.people
            for folderID in item.folderIds {
                itemIDsByFolderID[folderID, default: []].append(item.id)
            }
        }
        let members = folders.enumerated().map { offset, folder in
            OrganizationSuggester.FolderMembers(
                id: folder.id, name: folder.name, order: offset,
                itemIDs: itemIDsByFolderID[folder.id] ?? [],
                origin: folder.origin
            )
        }
        let dismissed = Set(orgStore.state.dismissedFilingSuggestions)
        let excluded = orgStore.excludedEmails()
        let suggestionIndex = OrganizationSuggester.SuggestionIndex(
            folders: members,
            peopleByItem: peopleByItem,
            ownDomains: own,
            companyByEmail: companyByEmail,
            excludedCompanyEmails: excluded,
            selfEmails: selfEmails,
            templates: MeetingFolder.projectTemplates,
            dismissedItemIDs: dismissed
        )
        for index in snapshot.items.indices where snapshot.items[index].kind == "meeting" && snapshot.items[index].folderIds.isEmpty {
            snapshot.items[index].suggestions = suggestionIndex.suggestions(
                forItem: snapshot.items[index].id,
                title: snapshot.items[index].title,
                people: snapshot.items[index].people
            )
        }

        let liveRules = orgStore.state.rules.filter { liveFolderIDs.contains($0.folderId) }
        let rawFolders = folderSummaries(
            for: folders,
            in: organizedMeetings,
            rules: liveRules,
            orgStore: orgStore
        )
        snapshot.folders = sortSidebarItems(
            rawFolders,
            mode: sidebarOrder.sort.folders,
            customOrder: sidebarOrder.customOrder.folders,
            key: \.id,
            name: \.name,
            count: \.count,
            lastAt: \.lastAt
        )
        snapshot.templates = MeetingFolder.projectTemplates.map {
            ProjectTemplateSummary(id: $0.id, name: $0.name, hint: $0.hint, suggestedKeywords: $0.suggestedKeywords)
        }
        snapshot.rules = liveRules
            .map { FilingRuleDTO(id: $0.id, folderId: $0.folderId, kind: $0.kind.rawValue, value: $0.value) }
        snapshot.selfEmails = selfEmails.sorted()
        snapshot.ownDomains = own.sorted()

        let rawTags = tags.allTags().map { TagSummary(name: $0.name, count: $0.count, lastAt: tagLastAt[$0.name]) }
        snapshot.tags = sortSidebarItems(
            rawTags,
            mode: sidebarOrder.sort.tags,
            customOrder: sidebarOrder.customOrder.tags,
            key: \.name,
            name: \.name,
            count: \.count,
            lastAt: \.lastAt
        )
        let hiddenPeople = Set(sidebarOrder.hidden.people)
        let hiddenCompanies = Set(sidebarOrder.hidden.companies)
        let allPersonEntries = buildPersonEntries(
            in: organizedMeetings,
            selfEmails: selfEmails,
            companyByEmail: companyByEmail,
            orgStore: orgStore,
            personMergeSuggestionsByKey: personMergeSuggestionsByKey
        )
        snapshot.people = filterAndSortPeople(
            allPersonEntries,
            limit: peopleLimit,
            mode: sidebarOrder.sort.people,
            customOrder: sidebarOrder.customOrder.people,
            hidden: hiddenPeople,
            only: nil
        )
        snapshot.hiddenPeople = hiddenPeople.isEmpty ? [] : filterAndSortPeople(
            allPersonEntries,
            limit: Int.max,
            mode: .az,
            customOrder: [],
            hidden: [],
            only: hiddenPeople
        )
        let allCompanySummaries = buildCompanySummaries(
            in: organizedMeetings,
            selfEmails: selfEmails,
            ownDomains: own,
            folders: folders,
            companyByEmail: companyByEmail,
            orgStore: orgStore
        )
        snapshot.companies = filterAndSortCompanies(
            allCompanySummaries,
            limit: companyLimit,
            mode: sidebarOrder.sort.companies,
            customOrder: sidebarOrder.customOrder.companies,
            hidden: hiddenCompanies,
            only: nil
        )
        snapshot.hiddenCompanies = hiddenCompanies.isEmpty ? [] : filterAndSortCompanies(
            allCompanySummaries,
            limit: nil,
            mode: .az,
            customOrder: [],
            hidden: [],
            only: hiddenCompanies
        )
        snapshot.sidebarOrder = sidebarOrder
    }

    static func resolvedCompanyByEmail(
        in items: [Item],
        selfEmails: Set<String>,
        ownDomains own: Set<String>,
        orgStore: OrganizationStore
    ) -> [String: OrganizationStore.ResolvedCompany] {
        var map: [String: OrganizationStore.ResolvedCompany] = [:]
        for item in items where item.kind == "meeting" {
            for person in item.people {
                guard let email = OrganizationStore.normalizeEmail(person.email) else { continue }
                if map[email] != nil { continue }
                if let resolved = orgStore.company(for: person, selfEmails: selfEmails, ownDomains: own) {
                    map[email] = resolved
                }
            }
        }
        return map
    }

    private static func normalizedCustomCompanyOrder(_ customOrder: [String], companies: [CompanySummary]) -> [String] {
        guard !customOrder.isEmpty else { return [] }
        let keyFor: (CompanySummary) -> String = { $0.id.isEmpty ? $0.domain : $0.id }
        var byExact: [String: String] = [:]
        var byDomain: [String: String] = [:]
        for co in companies {
            let k = keyFor(co)
            if !co.id.isEmpty { byExact[co.id] = k }
            if !co.domain.isEmpty {
                byExact[co.domain] = byExact[co.domain] ?? k
                byDomain[co.domain.lowercased()] = byDomain[co.domain.lowercased()] ?? k
            }
            for d in co.domains where !d.isEmpty {
                byDomain[d.lowercased()] = byDomain[d.lowercased()] ?? k
            }
        }
        var out: [String] = []
        var seen: Set<String> = []
        for raw in customOrder {
            let bare = raw.hasPrefix("co_dom_")
                ? String(raw.dropFirst("co_dom_".count)).lowercased()
                : raw.lowercased()
            let resolved = byExact[raw] ?? byDomain[bare] ?? raw
            if seen.insert(resolved).inserted { out.append(resolved) }
        }
        return out
    }

    private static func companyMatchesHiddenKeys(_ company: CompanySummary, hiddenKeys: Set<String>) -> Bool {
        guard !hiddenKeys.isEmpty else { return false }
        let idLower = company.id.lowercased()
        if !idLower.isEmpty && hiddenKeys.contains(idLower) { return true }
        let domLower = company.domain.lowercased()
        if !domLower.isEmpty && (hiddenKeys.contains(domLower) || hiddenKeys.contains("co_dom_\(domLower)")) {
            return true
        }
        for d in company.domains {
            let dl = d.lowercased()
            if !dl.isEmpty && (hiddenKeys.contains(dl) || hiddenKeys.contains("co_dom_\(dl)")) {
                return true
            }
        }
        return false
    }

    /// Backwards-compatible wrapper used by unit tests.
    static func companies(
        in items: [Item],
        ownDomains own: Set<String>,
        limit: Int? = nil,
        mode: SidebarSortMode = .count,
        customOrder: [String] = [],
        hidden: Set<String> = [],
        only: Set<String>? = nil
    ) -> [CompanySummary] {
        let orgStore = OrganizationStore(fileURL: nil)
        let byEmail = resolvedCompanyByEmail(in: items, selfEmails: [], ownDomains: own, orgStore: orgStore)
        return companies(
            in: items,
            selfEmails: [],
            ownDomains: own,
            folders: [],
            companyByEmail: byEmail,
            orgStore: orgStore,
            limit: limit,
            mode: mode,
            customOrder: customOrder,
            hidden: hidden,
            only: only
        )
    }

    /// Companies you meet with. Personal mail domains and your own company's
    /// domain never count.
    static func companies(
        in items: [Item],
        selfEmails: Set<String>,
        ownDomains own: Set<String>,
        folders: [MeetingFolder],
        companyByEmail: [String: OrganizationStore.ResolvedCompany],
        orgStore: OrganizationStore,
        limit: Int? = nil,
        mode: SidebarSortMode = .count,
        customOrder: [String] = [],
        hidden: Set<String> = [],
        only: Set<String>? = nil
    ) -> [CompanySummary] {
        let summaries = buildCompanySummaries(
            in: items,
            selfEmails: selfEmails,
            ownDomains: own,
            folders: folders,
            companyByEmail: companyByEmail,
            orgStore: orgStore
        )
        return filterAndSortCompanies(
            summaries,
            limit: limit,
            mode: mode,
            customOrder: customOrder,
            hidden: hidden,
            only: only
        )
    }

    private static func filterAndSortCompanies(
        _ summaries: [CompanySummary],
        limit: Int?,
        mode: SidebarSortMode,
        customOrder: [String],
        hidden: Set<String>,
        only: Set<String>?
    ) -> [CompanySummary] {
        let hiddenLower = Set(hidden.map { $0.lowercased() })
        let onlyLower = only.map { Set($0.map { $0.lowercased() }) }
        let filteredSummaries = summaries.filter { co in
            if companyMatchesHiddenKeys(co, hiddenKeys: hiddenLower) { return false }
            if let onlyLower {
                return companyMatchesHiddenKeys(co, hiddenKeys: onlyLower)
            }
            return true
        }
        return sortSidebarItems(
            filteredSummaries,
            mode: mode,
            customOrder: normalizedCustomCompanyOrder(customOrder, companies: filteredSummaries),
            limit: limit,
            key: { $0.id.isEmpty ? $0.domain : $0.id },
            name: \.name,
            count: \.count,
            lastAt: { $0.lastAt }
        )
    }

    private static func buildCompanySummaries(
        in items: [Item],
        selfEmails: Set<String>,
        ownDomains own: Set<String>,
        folders: [MeetingFolder],
        companyByEmail: [String: OrganizationStore.ResolvedCompany],
        orgStore: OrganizationStore
    ) -> [CompanySummary] {
        struct Bucket {
            var id: String
            var primaryDomain: String
            var domains: [String]
            var name: String
            var count: Int
            var membersByKey: [String: (person: MeetingPerson, primaryKeyPerson: MeetingPerson?, viaLink: Bool, count: Int)]
            var last: String
            var folderCounts: [String: Int]
            var unfiledCount: Int
        }

        let liveFolders = Dictionary(folders.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let companyRuleIDs = Set(orgStore.state.rules.filter { $0.kind == .company }.map { $0.value.lowercased() })
        var byCompanyID: [String: Bucket] = [:]

        // First collect company buckets per meeting.
        var meetingCompanySets: [(item: Item, companyIDs: Set<String>, genericPeople: [MeetingPerson], hasUnlinkedCorporate: Bool)] = []
        for item in items where item.kind == "meeting" {
            let uniquePeople = Set(item.people)
            var companyIDs: Set<String> = []
            var membersByCompany: [String: [String: (person: MeetingPerson, primaryKeyPerson: MeetingPerson?, viaLink: Bool)]] = [:]
            var resolvedByID: [String: OrganizationStore.ResolvedCompany] = [:]
            var genericPeople: [MeetingPerson] = []
            var hasUnlinkedCorporate = false

            for p in uniquePeople {
                if orgStore.isSelf(p, selfEmails: selfEmails) { continue }
                let canonicalMemberKey = p.key.isEmpty ? "" : orgStore.canonicalPersonKey(for: p.key)
                let hidden = orgStore.isHiddenPerson(key: p.key) || (!canonicalMemberKey.isEmpty && orgStore.isHiddenPerson(key: canonicalMemberKey))
                guard let email = OrganizationStore.normalizeEmail(p.email) else { continue }
                if let co = companyByEmail[email] {
                    companyIDs.insert(co.id)
                    resolvedByID[co.id] = co
                    if !hidden && !canonicalMemberKey.isEmpty {
                        let isPrimaryMatch = OrganizationStore.normalizedPersonKey(p.key) == canonicalMemberKey
                        var byKey = membersByCompany[co.id] ?? [:]
                        if var existing = byKey[canonicalMemberKey] {
                            if existing.person.name == nil, p.name != nil {
                                existing.person = p
                            }
                            if isPrimaryMatch, (existing.primaryKeyPerson?.name == nil || p.name != nil) {
                                existing.primaryKeyPerson = p
                            }
                            byKey[canonicalMemberKey] = existing
                        } else {
                            byKey[canonicalMemberKey] = (p, isPrimaryMatch ? p : nil, co.viaLink)
                        }
                        membersByCompany[co.id] = byKey
                    }
                } else if OrganizationStore.isGenericDomain(p.domain ?? "") {
                    if !hidden { genericPeople.append(p) }
                } else if let d = p.domain?.lowercased(), !own.contains(d) {
                    // External corporate attendee with no resolved company (e.g. "No Company" exclusion).
                    hasUnlinkedCorporate = true
                    if !hidden { genericPeople.append(p) }
                }
            }

            meetingCompanySets.append((item, companyIDs, genericPeople, hasUnlinkedCorporate))

            for cid in companyIDs {
                guard let co = resolvedByID[cid] else { continue }
                if let stored = orgStore.companyRecord(forIDOrDomain: cid), stored.hidden { continue }
                var bucket = byCompanyID[cid] ?? Bucket(
                    id: co.id,
                    primaryDomain: co.primaryDomain,
                    domains: co.domains.isEmpty ? (co.primaryDomain.isEmpty ? [] : [co.primaryDomain]) : co.domains,
                    name: co.name,
                    count: 0,
                    membersByKey: [:],
                    last: item.date,
                    folderCounts: [:],
                    unfiledCount: 0
                )
                bucket.count += 1
                for (memberKey, memberInfo) in membersByCompany[cid] ?? [:] {
                    if var entry = bucket.membersByKey[memberKey] {
                        entry.count += 1
                        if entry.person.name == nil, memberInfo.person.name != nil {
                            entry.person = memberInfo.person
                        }
                        if entry.primaryKeyPerson == nil, let pkPerson = memberInfo.primaryKeyPerson {
                            entry.primaryKeyPerson = pkPerson
                        } else if let pkPerson = memberInfo.primaryKeyPerson,
                                  entry.primaryKeyPerson?.name == nil,
                                  pkPerson.name != nil {
                            entry.primaryKeyPerson = pkPerson
                        }
                        bucket.membersByKey[memberKey] = entry
                    } else {
                        bucket.membersByKey[memberKey] = (memberInfo.person, memberInfo.primaryKeyPerson, memberInfo.viaLink, 1)
                    }
                }
                if item.date > bucket.last { bucket.last = item.date }
                if let fid = item.folderIds.first, liveFolders[fid] != nil {
                    bucket.folderCounts[fid, default: 0] += 1
                } else {
                    bucket.unfiledCount += 1
                }
                byCompanyID[cid] = bucket
            }
        }
        // Cross-domain link suggestions: unlinked person who only meets alongside one company (>= 2 meetings, no other company/unlinked corporate attendee).
        var linkStatsByPerson: [String: (name: String, email: String, companyCounts: [String: Int], sawOtherCompany: Bool)] = [:]
        for entry in meetingCompanySets where !entry.genericPeople.isEmpty {
            let coIDs = entry.companyIDs
            for gp in entry.genericPeople {
                guard let email = OrganizationStore.normalizeEmail(gp.email) else { continue }
                var stat = linkStatsByPerson[email] ?? (gp.displayName, email, [:], false)
                if gp.displayName != "Unknown" && stat.name == "Unknown" { stat.name = gp.displayName }
                if entry.hasUnlinkedCorporate || coIDs.count > 1 {
                    stat.sawOtherCompany = true
                } else if coIDs.count == 1, let onlyID = coIDs.first {
                    stat.companyCounts[onlyID, default: 0] += 1
                }
                linkStatsByPerson[email] = stat
            }
        }
        var bestLinkForCompany: [String: CompanyLinkSuggestionDTO] = [:]
        for stat in linkStatsByPerson.values where !stat.sawOtherCompany && stat.companyCounts.count == 1 {
            guard let (cid, cnt) = stat.companyCounts.first, cnt >= 2,
                  let bucket = byCompanyID[cid],
                  !orgStore.isPersonLinkDismissed(companyId: cid, email: stat.email) else { continue }
            let candidate = CompanyLinkSuggestionDTO(
                email: stat.email,
                name: stat.name,
                count: cnt,
                reason: "\(stat.name) (\(stat.email)) is in \(cnt) meetings with \(bucket.name)"
            )
            if let existing = bestLinkForCompany[cid] {
                if candidate.count > existing.count { bestLinkForCompany[cid] = candidate }
            } else {
                bestLinkForCompany[cid] = candidate
            }
        }

        // Keep surviving explicit companies visible in the snapshot even when they have
        // zero matching meetings (e.g. after removing a primary domain or creating/unlinking a company),
        // and include visible non-self explicit members who have zero recorded meetings yet.
        for record in orgStore.state.companies where !record.hidden {
            if byCompanyID[record.id] == nil {
                guard record.explicit else { continue }
                byCompanyID[record.id] = Bucket(
                    id: record.id,
                    primaryDomain: record.domains.first ?? "",
                    domains: record.domains,
                    name: record.name,
                    count: 0,
                    membersByKey: [:],
                    last: "",
                    folderCounts: [:],
                    unfiledCount: 0
                )
            }
            guard var bucket = byCompanyID[record.id] else { continue }
            for memberEmail in record.members {
                guard let norm = OrganizationStore.normalizeEmail(memberEmail) else { continue }
                let mp = MeetingPerson(name: nil, email: norm)
                guard !mp.key.isEmpty,
                      !orgStore.isSelf(mp, selfEmails: selfEmails) else { continue }
                let canonicalMemberKey = orgStore.canonicalPersonKey(for: mp.key)
                guard !canonicalMemberKey.isEmpty,
                      !orgStore.isHiddenPerson(key: mp.key),
                      !orgStore.isHiddenPerson(key: canonicalMemberKey),
                      bucket.membersByKey[canonicalMemberKey] == nil else { continue }
                let memberDomain = mp.domain?.lowercased()
                let viaLink = memberDomain.map { !record.domains.contains($0) } ?? true
                bucket.membersByKey[canonicalMemberKey] = (mp, nil, viaLink, 0)
            }
            byCompanyID[record.id] = bucket
        }

        let summaries = byCompanyID.values.map { bucket -> CompanySummary in
            var ruleOffer: RuleOfferDTO? = nil
            if !companyRuleIDs.contains(bucket.id.lowercased()),
               !orgStore.state.dismissedRuleOffers.contains(bucket.id),
               bucket.unfiledCount >= 1,
               let topFolder = bucket.folderCounts.max(by: { $0.value < $1.value }),
               topFolder.value >= 2,
               let fname = liveFolders[topFolder.key] {
                ruleOffer = RuleOfferDTO(folderId: topFolder.key, folderName: fname, unfiledCount: bucket.unfiledCount)
            }
            let members = bucket.membersByKey
                .map { canonicalKey, entry -> CompanyMemberSummary in
                    let personRecord = orgStore.personRecord(for: canonicalKey)
                    let canonicalEmail = OrganizationStore.normalizeEmail(personRecord?.primaryEmail)
                        ?? (canonicalKey.contains("@") && !canonicalKey.hasPrefix("name:") ? canonicalKey : nil)
                        ?? OrganizationStore.normalizeEmail(entry.person.email)
                    let canonicalName: String = {
                        if let pref = personRecord?.displayName?.trimmingCharacters(in: .whitespacesAndNewlines), !pref.isEmpty {
                            return pref
                        }
                        if let pkPerson = entry.primaryKeyPerson, pkPerson.name != nil {
                            return pkPerson.displayName
                        }
                        if entry.person.name != nil {
                            return entry.person.displayName
                        }
                        if let canonicalEmail {
                            return MeetingPerson(name: nil, email: canonicalEmail).displayName
                        }
                        return entry.person.displayName
                    }()
                    let canonicalDomain = canonicalEmail.flatMap { MeetingPerson(name: nil, email: $0).domain } ?? entry.person.domain
                    return CompanyMemberSummary(
                        key: canonicalKey,
                        name: canonicalName,
                        email: canonicalEmail ?? entry.person.email,
                        domain: canonicalDomain,
                        viaLink: entry.viaLink,
                        count: entry.count
                    )
                }
                .sorted { lhs, rhs in
                    if lhs.count != rhs.count { return lhs.count > rhs.count }
                    let nameOrder = compareName(lhs.name, rhs.name)
                    if nameOrder != .orderedSame { return nameOrder == .orderedAscending }
                    return lhs.key < rhs.key
                }
            return CompanySummary(
                id: bucket.id,
                domain: bucket.primaryDomain,
                domains: bucket.domains,
                name: bucket.name,
                count: bucket.count,
                people: members.count,
                members: members,
                lastAt: bucket.last,
                ruleOffer: ruleOffer,
                linkSuggestion: bestLinkForCompany[bucket.id]
            )
        }
        return summaries
    }

    /// Backwards-compatible wrapper used by unit tests.
    static func people(
        in items: [Item],
        excludingEmail userEmail: String?,
        limit: Int,
        mode: SidebarSortMode = .count,
        customOrder: [String] = [],
        hidden: Set<String> = [],
        only: Set<String>? = nil
    ) -> [PersonSummary] {
        var selfEmails: Set<String> = []
        if let e = OrganizationStore.normalizeEmail(userEmail) { selfEmails.insert(e) }
        return people(
            in: items,
            selfEmails: selfEmails,
            companyByEmail: [:],
            orgStore: OrganizationStore(fileURL: nil),
            limit: limit,
            mode: mode,
            customOrder: customOrder,
            hidden: hidden,
            only: only
        )
    }

    private struct IndexedPersonEntry {
        let allKeys: Set<String>
        let summary: PersonSummary
    }

    /// Everyone you've met with (grouped by merged canonical person identity).
    static func people(
        in items: [Item],
        selfEmails: Set<String>,
        companyByEmail: [String: OrganizationStore.ResolvedCompany],
        orgStore: OrganizationStore,
        limit: Int,
        mode: SidebarSortMode = .count,
        customOrder: [String] = [],
        hidden: Set<String> = [],
        only: Set<String>? = nil,
        personMergeSuggestionsByKey: [String: VoiceMergeSuggestionDTO] = [:]
    ) -> [PersonSummary] {
        let entries = buildPersonEntries(
            in: items,
            selfEmails: selfEmails,
            companyByEmail: companyByEmail,
            orgStore: orgStore,
            personMergeSuggestionsByKey: personMergeSuggestionsByKey
        )
        return filterAndSortPeople(
            entries,
            limit: limit,
            mode: mode,
            customOrder: customOrder,
            hidden: hidden,
            only: only
        )
    }

    private static func filterAndSortPeople(
        _ entries: [IndexedPersonEntry],
        limit: Int,
        mode: SidebarSortMode,
        customOrder: [String],
        hidden: Set<String>,
        only: Set<String>?
    ) -> [PersonSummary] {
        let hiddenLower = Set(hidden.flatMap { OrganizationStore.personKeyVariants(for: $0) })
        let onlyLower = only.map { Set($0.flatMap { OrganizationStore.personKeyVariants(for: $0) }) }
        let summaries = entries.compactMap { entry -> PersonSummary? in
            if !entry.allKeys.isDisjoint(with: hiddenLower) { return nil }
            if let onlyLower, entry.allKeys.isDisjoint(with: onlyLower) { return nil }
            return entry.summary
        }
        return sortSidebarItems(
            summaries,
            mode: mode,
            customOrder: customOrder,
            limit: limit,
            key: \.key,
            name: \.name,
            count: \.count,
            lastAt: { $0.lastAt }
        )
    }

    private static func buildPersonEntries(
        in items: [Item],
        selfEmails: Set<String>,
        companyByEmail: [String: OrganizationStore.ResolvedCompany],
        orgStore: OrganizationStore,
        personMergeSuggestionsByKey: [String: VoiceMergeSuggestionDTO]
    ) -> [IndexedPersonEntry] {
        struct PersonBucket {
            let key: String
            var primaryPerson: MeetingPerson
            var primaryKeyPerson: MeetingPerson?
            var preferredName: String?
            var primaryEmail: String?
            var emails: Set<String>
            var aliasKeys: Set<String>
            var meetingIDs: Set<String>
            var last: String
        }

        var byKey: [String: PersonBucket] = [:]
        for item in items where item.kind == "meeting" {
            for p in Set(item.people) where !p.key.isEmpty && !orgStore.isSelf(p, selfEmails: selfEmails) && !orgStore.isHiddenPerson(key: p.key) {
                let rawKeyLower = OrganizationStore.normalizedPersonKey(p.key)
                let canonicalKey = orgStore.canonicalPersonKey(for: rawKeyLower)
                let personRecord = orgStore.personRecord(for: canonicalKey)
                let emailNorm = OrganizationStore.normalizeEmail(p.email)

                if var entry = byKey[canonicalKey] {
                    entry.meetingIDs.insert(item.id)
                    if item.date > entry.last { entry.last = item.date }
                    if rawKeyLower == canonicalKey {
                        if entry.primaryKeyPerson == nil || (entry.primaryKeyPerson?.name == nil && p.name != nil) {
                            entry.primaryKeyPerson = p
                        }
                    }
                    if entry.primaryPerson.name == nil, p.name != nil {
                        entry.primaryPerson = p
                    }
                    if rawKeyLower != canonicalKey {
                        entry.aliasKeys.insert(rawKeyLower)
                    }
                    if let emailNorm {
                        entry.emails.insert(emailNorm)
                        if rawKeyLower == canonicalKey && entry.primaryEmail == nil {
                            entry.primaryEmail = emailNorm
                        }
                    }
                    byKey[canonicalKey] = entry
                } else {
                    var emails = Set<String>()
                    if let emailNorm { emails.insert(emailNorm) }
                    if let recEmail = personRecord?.primaryEmail?.lowercased(), !recEmail.isEmpty {
                        emails.insert(recEmail)
                    }
                    var aliases = Set<String>()
                    if rawKeyLower != canonicalKey {
                        aliases.insert(rawKeyLower)
                    }
                    if let personRecord {
                        for alias in personRecord.aliasKeys {
                            let clean = OrganizationStore.normalizedPersonKey(alias)
                            if !clean.isEmpty && clean != canonicalKey {
                                aliases.insert(clean)
                                if clean.contains("@") && !clean.hasPrefix("name:") {
                                    emails.insert(clean)
                                }
                            }
                        }
                    }
                    let normalizedRecordPrimary = OrganizationStore.normalizeEmail(personRecord?.primaryEmail)
                    let aliasVariants = Set(aliases.flatMap { OrganizationStore.personKeyVariants(for: $0) })
                    let recordPrimaryEmail = normalizedRecordPrimary.flatMap {
                        aliasVariants.contains($0) ? nil : $0
                    }
                    let effectivePrimaryEmail = recordPrimaryEmail
                        ?? ((canonicalKey.contains("@") && !canonicalKey.hasPrefix("name:"))
                            ? canonicalKey
                            : (rawKeyLower == canonicalKey ? emailNorm : nil))
                    byKey[canonicalKey] = PersonBucket(
                        key: canonicalKey,
                        primaryPerson: p,
                        primaryKeyPerson: rawKeyLower == canonicalKey ? p : nil,
                        preferredName: personRecord?.displayName,
                        primaryEmail: effectivePrimaryEmail,
                        emails: emails,
                        aliasKeys: aliases,
                        meetingIDs: [item.id],
                        last: item.date
                    )
                }
            }
        }
        return byKey.values.map { entry -> IndexedPersonEntry in
            let allKeysForEntry = Set(OrganizationStore.personKeyVariants(for: entry.key))
                .union(entry.aliasKeys.flatMap { OrganizationStore.personKeyVariants(for: $0) })
                .union(entry.emails)

            let sortedEmails = entry.emails.sorted()
            let primaryEmail = entry.primaryEmail ?? entry.primaryKeyPerson?.email ?? sortedEmails.first
            let emailNorm = OrganizationStore.normalizeEmail(primaryEmail)
            let resolved = emailNorm.flatMap { companyByEmail[$0] }
                ?? sortedEmails.compactMap { companyByEmail[$0] }.first
            let orderedEmails: [String] = {
                var list: [String] = []
                if let emailNorm { list.append(emailNorm) }
                for other in sortedEmails where other != emailNorm {
                    list.append(other)
                }
                return list
            }()
            let displayName: String = {
                if let pref = entry.preferredName?.trimmingCharacters(in: .whitespacesAndNewlines), !pref.isEmpty {
                    return pref
                }
                if let primaryKeyPerson = entry.primaryKeyPerson, primaryKeyPerson.name != nil {
                    return primaryKeyPerson.displayName
                }
                if entry.primaryPerson.name != nil {
                    return entry.primaryPerson.displayName
                }
                if let emailNorm {
                    return MeetingPerson(name: nil, email: emailNorm).displayName
                }
                return entry.primaryPerson.displayName
            }()
            let domain = emailNorm.flatMap { MeetingPerson(name: nil, email: $0).domain } ?? entry.primaryPerson.domain
            let sortedAliases = entry.aliasKeys.sorted()
            let suggestion: VoiceMergeSuggestionDTO? = {
                for variant in OrganizationStore.personKeyVariants(for: entry.key) {
                    if let direct = personMergeSuggestionsByKey[variant] {
                        return direct
                    }
                }
                for aliasKey in sortedAliases {
                    for variant in OrganizationStore.personKeyVariants(for: aliasKey) {
                        if let aliasMatch = personMergeSuggestionsByKey[variant] {
                            return aliasMatch
                        }
                    }
                }
                return entry.emails.compactMap { personMergeSuggestionsByKey[$0] }.first
            }()

            let summary = PersonSummary(
                key: entry.key,
                name: displayName,
                email: primaryEmail,
                domain: domain,
                emails: orderedEmails,
                aliasKeys: sortedAliases,
                companyId: resolved?.id,
                companyName: resolved?.name,
                viaLink: resolved?.viaLink ?? false,
                count: entry.meetingIDs.count,
                lastAt: entry.last,
                mergeSuggestion: suggestion
            )
            return IndexedPersonEntry(allKeys: allKeysForEntry, summary: summary)
        }
    }

    struct OrgResult: Encodable {
        let ok: Bool
        var folderId: String? = nil
        var companyId: String? = nil
        var ruleId: String? = nil
        var sidebarOrder: SidebarOrderSnapshot? = nil
        var changed: Bool? = nil
        var undo: OrganizationStore.CompanyLinkUndo? = nil
        var filedCount: Int? = nil
        var restoredCount: Int? = nil
        var ruleUndo: OrganizationStore.EntityRuleUndo? = nil
        var confirmationRequired: Bool? = nil
        var affectedCount: Int? = nil
    }

    struct AutoTagResult: Encodable, Equatable {
        let ok: Bool
        let tags: [String]
    }

    struct OrgMergePeopleResult: Encodable {
        let ok: Bool
        var primaryKey: String? = nil
        var mergedKeys: [String] = []
        var consumedKeys: [String] = []
        var undoToken: String? = nil
    }

    struct OrgUndoMergePeopleResult: Encodable {
        let ok: Bool
        let primaryKey: String?
        let restored: Bool
    }

    struct OrgUnmergePersonAliasResult: Encodable {
        let ok: Bool
        let changed: Bool
    }

    private struct MergePeopleParams: Decodable {
        var primaryKey: String
        var sourceKeys: [String]
        var displayName: String?
        var rejectedKeys: [String]?
    }

    private struct UndoMergePeopleParams: Decodable {
        var undoToken: String
    }

    private struct UnmergePersonAliasParams: Decodable {
        var primaryKey: String
        var aliasKey: String
    }

    private struct DismissPersonMergeParams: Decodable {
        var keys: [String]
    }

    func handleOrganization(method: String, params: [String: Any]) async throws -> any Encodable {
        let appState = try requireAppState()
        await appState.localMeetingSyncManager.ensureIdentityHydrated()
        if method == RPCMethod.orgAutoTag.rawValue {
            return try handleAutoTag(params: params, appState: appState)
        }
        switch method {
        case RPCMethod.orgMergePeople.rawValue:
            let p = try BridgeParams.decode(MergePeopleParams.self, from: params)
            let outcome = try await appState.mergePersonIdentities(
                primaryKey: p.primaryKey,
                sourceKeys: p.sourceKeys,
                displayName: p.displayName,
                rejectedKeys: p.rejectedKeys ?? []
            )
            push("voice.enrollState", payload: voiceStatusSnapshot(appState: appState))
            push("feed.changed", payload: nil)
            return OrgMergePeopleResult(
                ok: true,
                primaryKey: outcome.primaryKey,
                mergedKeys: outcome.mergedKeys,
                consumedKeys: outcome.consumedKeys,
                undoToken: outcome.undoToken
            )

        case RPCMethod.orgUndoMergePeople.rawValue:
            let p = try BridgeParams.decode(UndoMergePeopleParams.self, from: params)
            let outcome = try await appState.undoPersonMerge(undoToken: p.undoToken)
            push("voice.enrollState", payload: voiceStatusSnapshot(appState: appState))
            push("feed.changed", payload: nil)
            return OrgUndoMergePeopleResult(
                ok: true,
                primaryKey: outcome.primaryKey,
                restored: outcome.restored
            )

        case RPCMethod.orgUnmergePersonAlias.rawValue:
            let p = try BridgeParams.decode(UnmergePersonAliasParams.self, from: params)
            let changed = try await appState.unmergePersonAlias(
                primaryKey: p.primaryKey,
                aliasKey: p.aliasKey
            )
            push("voice.enrollState", payload: voiceStatusSnapshot(appState: appState))
            push("feed.changed", payload: nil)
            return OrgUnmergePersonAliasResult(ok: true, changed: changed)

        case RPCMethod.orgDismissPersonMerge.rawValue:
            let p = try BridgeParams.decode(DismissPersonMergeParams.self, from: params)
            try await appState.dismissPersonMergeSuggestion(keys: p.keys)
            push("voice.enrollState", payload: voiceStatusSnapshot(appState: appState))
            push("feed.changed", payload: nil)
            return OrgMergePeopleResult(ok: true)

        default:
            break
        }
        let detectedSelfEmails: Set<String>
        if method == RPCMethod.orgSetEntityRule.rawValue && params["applyToExisting"] != nil {
            detectedSelfEmails = await appState.calendarHintSource.currentUserEmails()
        } else {
            detectedSelfEmails = []
        }
        return try Self.applyOrganization(
            method: method,
            params: params,
            folders: appState.meetingFolderStore,
            assigner: DataStoreMeetingFolderAssigner(appState: appState),
            tags: TagStore.shared,
            orgStore: .shared,
            sidebarOrder: SidebarOrderStore.shared,
            ledger: MeetingAutoFileLedger.shared,
            userEmail: appState.settingsManager.userEmail,
            detectedSelfEmails: detectedSelfEmails
        )
    }

    private struct AutoTagParams: Decodable {
        var itemId: String?
    }

    private func handleAutoTag(params: [String: Any], appState: AppState) throws -> AutoTagResult {
        let p = try BridgeParams.decode(AutoTagParams.self, from: params)
        guard let itemId = p.itemId?.trimmingCharacters(in: .whitespacesAndNewlines),
              !itemId.isEmpty
        else { return AutoTagResult(ok: false, tags: []) }

        return Self.applyAutoTag(
            itemId: itemId,
            dataStore: appState.dataStore,
            feedItems: appState.feedManager.items,
            tags: TagStore.shared
        )
    }

    static func applyAutoTag(
        itemId: String,
        dataStore: DataStore,
        feedItems: [FeedItem],
        tags: TagStore
    ) -> AutoTagResult {
        if let uuid = UUID(uuidString: itemId) {
            if let meeting = dataStore.meetingEntry(id: uuid) {
                let text = [meeting.enhancedNotes, meeting.summary, meeting.userNotes, meeting.postMeetingNotes]
                    .compactMap { $0 }
                    .joined(separator: " ")
                return applyAutoTag(
                    itemId: uuid.uuidString,
                    title: meeting.displayTitle,
                    text: text,
                    appName: meeting.detectedApp,
                    bundleId: nil,
                    url: meeting.conferencingURL,
                    kind: "meeting",
                    tags: tags
                )
            }
            if let dictation = dataStore.dictationEntry(id: uuid) {
                return applyAutoTag(
                    itemId: uuid.uuidString,
                    title: dictation.windowTitle ?? "",
                    text: dictation.text,
                    appName: dictation.appName.isEmpty ? nil : dictation.appName,
                    bundleId: dictation.bundleId.isEmpty ? nil : dictation.bundleId,
                    url: dictation.browserURL,
                    kind: "dictation",
                    tags: tags
                )
            }
            if let memo = dataStore.memoEntry(id: uuid) {
                return applyAutoTag(
                    itemId: uuid.uuidString,
                    title: memo.displayTitle,
                    text: memo.text,
                    appName: nil,
                    bundleId: nil,
                    url: nil,
                    kind: "memo",
                    tags: tags
                )
            }
        }

        if let item = feedItems.first(where: { $0.id.uuidString.caseInsensitiveCompare(itemId) == .orderedSame }) {
            let kind: String
            switch item.kind {
            case .dictation: kind = "dictation"
            case .command: kind = "command"
            case .meeting: kind = "meeting"
            case .memo: kind = "memo"
            case .achievement, .journal: kind = "note"
            }
            let title = (item.windowTitle?.isEmpty == false ? item.windowTitle : nil) ?? item.metadata["title"] ?? ""
            return applyAutoTag(
                itemId: item.id.uuidString,
                title: title,
                text: item.text,
                appName: item.appName,
                bundleId: item.bundleId,
                url: item.browserURL,
                kind: kind,
                tags: tags
            )
        }

        try? tags.reloadIfLoadFailed()
        return AutoTagResult(ok: false, tags: tags.tags(for: itemId))
    }

    /// Runs deterministic auto-tagging, merges with existing tags (de-duplicated),
    /// persists to `tags`, and returns the merged tags.
    static func applyAutoTag(
        itemId: String,
        title: String,
        text: String,
        appName: String?,
        bundleId: String?,
        url: String?,
        kind: String,
        tags: TagStore
    ) -> AutoTagResult {
        do {
            try tags.reloadIfLoadFailed()
        } catch {
            return AutoTagResult(ok: false, tags: tags.tags(for: itemId))
        }
        let suggested = OrganizationSuggester.autoTags(
            title: title,
            text: text,
            appName: appName,
            bundleId: bundleId,
            url: url,
            kind: kind
        )
        let existing = tags.tags(for: itemId)
        let combined = existing + suggested
        if !combined.isEmpty {
            do {
                try tags.setTagsOrThrow(combined, for: itemId)
            } catch {
                return AutoTagResult(ok: false, tags: tags.tags(for: itemId))
            }
        }
        return AutoTagResult(ok: true, tags: tags.tags(for: itemId))
    }

    /// Executes every rollback step without aborting early on failure.
    /// If all steps succeed, rethrows `originalError` (preserving any prior
    /// rollback failure). If any rollback step fails, logs each failure, posts
    /// `.organizationChanged` so UI reloads actual persisted state, and throws
    /// `OrganizationError.rollbackFailed`.
    static func rollbackOrThrow(
        _ steps: [(String, () throws -> Void)],
        originalError: Error
    ) throws -> Never {
        var failedLabels: [String] = []
        if case OrganizationError.rollbackFailed(let prior) = originalError {
            failedLabels.append(prior)
        }
        for (label, action) in steps {
            do {
                try action()
            } catch {
                NSLog("Resonant: rollback failed for \(label): \(error.localizedDescription)")
                failedLabels.append(label)
            }
        }
        if !failedLabels.isEmpty {
            NotificationCenter.default.post(name: .organizationChanged, object: nil)
            throw OrganizationError.rollbackFailed(failedLabels.joined(separator: ", "))
        }
        throw originalError
    }

    private static func matchingRuleMeetings(
        snapshots: [MeetingFolderSnapshot],
        kind: OrganizationStore.FilingRule.Kind,
        value: String,
        targetFolderID: String,
        liveFolderIDs: Set<String>,
        orgStore: OrganizationStore,
        userEmail: String?,
        detectedSelfEmails: Set<String>
    ) -> [MeetingFolderSnapshot] {
        let normValue = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normValue.isEmpty, kind == .company || kind == .person else { return [] }

        let selfEmails = orgStore.effectiveSelfEmails(userEmail: userEmail, detectedEmails: detectedSelfEmails)
        let own = orgStore.effectiveOwnDomains(selfEmails: selfEmails, meetings: snapshots.map(\.people))
        let excluded = orgStore.excludedEmails()

        var companyByEmail: [String: OrganizationStore.ResolvedCompany] = [:]
        if kind == .company {
            for snap in snapshots {
                for person in snap.people {
                    guard let email = OrganizationStore.normalizeEmail(person.email), companyByEmail[email] == nil else {
                        continue
                    }
                    if let resolved = orgStore.company(for: person, selfEmails: selfEmails, ownDomains: own) {
                        companyByEmail[email] = resolved
                    }
                }
            }
        }

        var targetCompanyIdentifiers: Set<String> = [normValue]
        if kind == .company {
            if normValue.hasPrefix("co_dom_") {
                let bare = String(normValue.dropFirst("co_dom_".count))
                if !bare.isEmpty { targetCompanyIdentifiers.insert(bare) }
            } else if normValue.contains("."), !normValue.hasPrefix("co_") {
                targetCompanyIdentifiers.insert(OrganizationStore.implicitCompanyID(forDomain: normValue).lowercased())
            }
            if let record = orgStore.companyRecord(forIDOrDomain: normValue) {
                targetCompanyIdentifiers.insert(record.id.lowercased())
                for d in record.domains where !d.isEmpty {
                    let dl = d.lowercased()
                    targetCompanyIdentifiers.insert(dl)
                    targetCompanyIdentifiers.insert(OrganizationStore.implicitCompanyID(forDomain: dl).lowercased())
                }
            }
        }

        let conflictingPersonRules = orgStore.state.rules.filter {
            guard $0.kind == .person && liveFolderIDs.contains($0.folderId) && $0.folderId != targetFolderID else {
                return false
            }
            if kind == .person && $0.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normValue {
                return false
            }
            return true
        }

        return snapshots.filter { snap in
            if !conflictingPersonRules.isEmpty {
                let personKeys = Set(snap.people.flatMap { person -> [String] in
                    var list: [String] = []
                    if !person.key.isEmpty { list.append(person.key.lowercased()) }
                    if let email = person.email?.lowercased() { list.append(email) }
                    return list
                })
                if conflictingPersonRules.contains(where: {
                    personKeys.contains($0.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                }) {
                    return false
                }
            }

            switch kind {
            case .person:
                let personKeys = Set(snap.people.flatMap { person -> [String] in
                    var list: [String] = []
                    if !person.key.isEmpty { list.append(person.key.lowercased()) }
                    if let email = person.email?.lowercased() { list.append(email) }
                    return list
                })
                return personKeys.contains(normValue)
            case .company:
                var identifiers: Set<String> = []
                for person in snap.people {
                    if orgStore.isSelf(person, selfEmails: selfEmails) { continue }
                    let email = OrganizationStore.normalizeEmail(person.email)
                    if let email, let resolved = companyByEmail[email] {
                        identifiers.insert(resolved.id.lowercased())
                        for d in resolved.domains {
                            let dl = d.lowercased()
                            identifiers.insert(dl)
                            identifiers.insert(OrganizationStore.implicitCompanyID(forDomain: dl).lowercased())
                        }
                    } else if let email, excluded.contains(email) {
                        continue
                    } else if let domain = person.domain?.lowercased(),
                              !OrganizationStore.isGenericDomain(domain),
                              !own.contains(domain) {
                        identifiers.insert(domain)
                        identifiers.insert(OrganizationStore.implicitCompanyID(forDomain: domain).lowercased())
                    }
                }
                return !identifiers.isDisjoint(with: targetCompanyIdentifiers)
            case .series, .titleContains:
                return false
            }
        }
    }

    /// The org.* methods, separated from the bridge so tests can drive them.
    static func applyOrganization(
        method: String,
        params: [String: Any],
        folders: MeetingFolderStore,
        assigner: MeetingFolderAssigning,
        tags: TagStore,
        orgStore: OrganizationStore? = nil,
        sidebarOrder: SidebarOrderStore? = nil,
        ledger: MeetingAutoFileLedger? = nil,
        userEmail: String? = nil,
        detectedSelfEmails: Set<String> = []
    ) throws -> OrgResult {
        let orgStore = orgStore ?? OrganizationStore(fileURL: nil)
        let sidebarOrder = sidebarOrder ?? SidebarOrderStore(fileURL: nil)
        let string = { (key: String) -> String in (params[key] as? String) ?? "" }
        func validName(_ raw: String, excluding id: String? = nil) throws -> String {
            let name = raw.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            guard !name.isEmpty else { throw OrganizationError.emptyName }
            if let clash = folders.folders.first(where: { $0.id != id && $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
                throw OrganizationError.duplicateName(clash.name)
            }
            return name
        }
        func knownFolder(_ id: String) throws -> MeetingFolder {
            try folders.reloadIfLoadFailed()
            guard let folder = folders.folder(for: id) else { throw OrganizationError.unknownFolder }
            return folder
        }
        func applyManualFolderAssignment(itemID: String, targetFolderID: String?) throws {
            _ = try assigner.folderID(forMeeting: itemID)
            try ledger?.reloadIfLoadFailed()
            try orgStore.reloadIfLoadFailed()
            let previousLedger = ledger?.handled
            let previousOrgState = orgStore.state
            try ledger?.markHandledOrThrow([itemID])
            do {
                try orgStore.clearAutoFiledOrThrow(meetingId: itemID)
            } catch {
                var steps: [(String, () throws -> Void)] = []
                if let previousLedger {
                    steps.append(("auto-file ledger", { try ledger?.restoreHandled(previousLedger) }))
                }
                try Self.rollbackOrThrow(steps, originalError: error)
            }
            do {
                try assigner.assign(folderID: targetFolderID, toMeeting: itemID)
            } catch {
                var steps: [(String, () throws -> Void)] = [
                    ("organization state", { try orgStore.restoreState(previousOrgState) }),
                ]
                if let previousLedger {
                    steps.append(("auto-file ledger", { try ledger?.restoreHandled(previousLedger) }))
                }
                try Self.rollbackOrThrow(steps, originalError: error)
            }
        }

        func migrateSidebarAfterDomainRemoval(_ removal: OrganizationStore.DomainRemovalResult?, previousOrgState: OrganizationStore.State) throws {
            guard let removal, removal.companyID != removal.previousCompanyID else { return }
            var oldKeys = [removal.previousCompanyID, removal.removedDomain]
            if removal.previousCompanyID.hasPrefix("co_dom_") {
                oldKeys.append(String(removal.previousCompanyID.dropFirst("co_dom_".count)))
            }
            do {
                try sidebarOrder.replaceCustomItemOrThrow(from: oldKeys, to: removal.companyID, in: .companies, notify: false)
            } catch {
                try Self.rollbackOrThrow(
                    [("organization state", { try orgStore.restoreState(previousOrgState) })],
                    originalError: error
                )
            }
        }

        switch method {
        case "org.createFolder":
            try folders.reloadIfLoadFailed()
            let name = try validName(string("name"))
            let templateId = (params["templateId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let rawOrigin = (params["origin"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let itemID = (params["itemId"] as? String).flatMap { $0.isEmpty ? nil : $0 }
            if let itemID {
                _ = try assigner.folderID(forMeeting: itemID)
                try ledger?.reloadIfLoadFailed()
                try orgStore.reloadIfLoadFailed()
            }
            let tmpl = templateId.flatMap { tid in MeetingFolder.projectTemplates.first { $0.id == tid } }
            let resolvedOrigin = tmpl.map { "template:\($0.id)" } ?? ((rawOrigin?.isEmpty == false) ? rawOrigin! : "user")
            let emoji = MeetingFolder.normalizedEmoji(params["emoji"] as? String)
            let previousFolders = folders.folders
            let folder = try folders.addFolderOrThrow(
                id: nil,
                name: name,
                origin: resolvedOrigin,
                iconName: tmpl?.iconName ?? "folder.fill",
                colorHex: tmpl?.colorHex ?? "#5E6AD2",
                emoji: emoji
            )
            if let itemID {
                do {
                    try applyManualFolderAssignment(itemID: itemID, targetFolderID: folder.id)
                } catch {
                    // All or nothing: don't leave an empty project whose name
                    // then blocks the retry as a duplicate.
                    try Self.rollbackOrThrow(
                        [("meeting folders", { try folders.restoreFolders(previousFolders) })],
                        originalError: error
                    )
                }
            }
            NotificationCenter.default.post(name: .organizationChanged, object: nil)
            return OrgResult(ok: true, folderId: folder.id)

        case "org.renameFolder":
            let folder = try knownFolder(string("folderId"))
            let emojiUpdate: MeetingFolder.EmojiUpdate
            if params.keys.contains("emoji") {
                if let rawString = params["emoji"] as? String {
                    let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        emojiUpdate = .set(nil)
                    } else if let valid = MeetingFolder.normalizedEmoji(trimmed) {
                        emojiUpdate = .set(valid)
                    } else {
                        emojiUpdate = .keep
                    }
                } else if params["emoji"] == nil || params["emoji"] is NSNull {
                    emojiUpdate = .set(nil)
                } else {
                    emojiUpdate = .keep
                }
            } else {
                emojiUpdate = .keep
            }
            try folders.updateFolderOrThrow(
                id: folder.id,
                name: try validName(string("name"), excluding: folder.id),
                emoji: emojiUpdate
            )

        case "org.deleteFolder":
            try folders.reloadIfLoadFailed()
            try orgStore.reloadIfLoadFailed()
            let folder = try knownFolder(string("folderId"))
            let previousFolders = folders.folders
            let previousOrgState = orgStore.state
            var previousLedger: Set<String>?
            var ledgerMutated = false
            var foldersMutated = false
            var orgStoreMutated = false
            do {
                _ = try assigner.clearFolderAssignments(folderID: folder.id) { assignedIDs in
                    let autoFiledAssignedIDs = assignedIDs.filter { orgStore.state.filedByRuleMeetings[$0] != nil }
                    if !autoFiledAssignedIDs.isEmpty, let ledger {
                        try ledger.reloadIfLoadFailed()
                        let snapshot = ledger.handled
                        let handledKeys = Set(snapshot.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
                        let missing = autoFiledAssignedIDs.filter {
                            !handledKeys.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                        }
                        if !missing.isEmpty {
                            previousLedger = snapshot
                            try ledger.markHandledOrThrow(missing)
                            ledgerMutated = true
                        }
                    }
                    try folders.deleteFolderOrThrow(id: folder.id)
                    foldersMutated = true
                    try orgStore.removeRules(forFolderId: folder.id, clearingAutoFiledMeetings: assignedIDs, notify: false)
                    orgStoreMutated = true
                }
            } catch {
                var steps: [(String, () throws -> Void)] = []
                if orgStoreMutated {
                    steps.append(("organization rules", { try orgStore.restoreState(previousOrgState) }))
                }
                if foldersMutated {
                    steps.append(("meeting folders", { try folders.restoreFolders(previousFolders) }))
                }
                if ledgerMutated, let previousLedger, let ledger {
                    steps.append(("auto-file ledger", { try ledger.restoreHandled(previousLedger) }))
                }
                try Self.rollbackOrThrow(steps, originalError: error)
            }
            sidebarOrder.removeCustomItem(folder.id, in: .folders, notify: false)

        case "org.addToFolder":
            let folder = try knownFolder(string("folderId"))
            let itemID = string("itemId")
            try applyManualFolderAssignment(itemID: itemID, targetFolderID: folder.id)

        case "org.removeFromFolder":
            let itemID = string("itemId")
            let expectedFolderID = string("folderId").trimmingCharacters(in: .whitespacesAndNewlines)
            if !expectedFolderID.isEmpty {
                let currentFolderID = try assigner.folderID(forMeeting: itemID)
                guard currentFolderID == expectedFolderID else {
                    return OrgResult(ok: true)
                }
            }
            try applyManualFolderAssignment(itemID: itemID, targetFolderID: nil)

        case "org.setTags":
            try tags.setTagsOrThrow(params["tags"] as? [String] ?? [], for: string("itemId"))
            return OrgResult(ok: true)

        case "org.renameTag":
            let oldName = string("oldName").trimmingCharacters(in: .whitespacesAndNewlines)
            let newName = string("newName").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !oldName.isEmpty, !newName.isEmpty else { throw OrganizationError.emptyName }
            try tags.renameTagOrThrow(from: oldName, to: newName, notify: false)

        case "org.deleteTag":
            let name = string("name").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty, try tags.deleteTagOrThrow(name: name, notify: false) else {
                throw OrganizationError.unknownTag
            }
            sidebarOrder.removeCustomItem(name, in: .tags, notify: false)

        case "org.setPersonCompany":
            let cid = params["companyId"] as? String
            let cname = params["companyName"] as? String
            let res = try orgStore.setPersonCompanyWithUndoInfo(email: string("email"), companyId: cid, companyName: cname)
            return OrgResult(
                ok: true,
                companyId: res.companyID,
                changed: res.changed,
                undo: res.undo
            )

        case "org.addCompanyDomain":
            do {
                let res = try orgStore.addCompanyDomainWithUndoInfo(
                    companyId: string("companyId"),
                    rawDomain: string("domain"),
                    email: params["email"] as? String
                )
                return OrgResult(
                    ok: true,
                    changed: res.changed,
                    undo: res.undo
                )
            } catch let err as OrganizationStore.DomainAddError {
                throw OrganizationError.domainAddError(err.localizedDescription)
            }

        case "org.removeCompanyDomain":
            try orgStore.reloadIfLoadFailed()
            let previousOrgState = orgStore.state
            let removal = try orgStore.removeCompanyDomain(
                companyId: string("companyId"),
                domain: string("domain"),
                notify: false
            )
            try migrateSidebarAfterDomainRemoval(removal, previousOrgState: previousOrgState)
            NotificationCenter.default.post(name: .organizationChanged, object: nil)
            return OrgResult(ok: true, companyId: removal?.companyID)

        case "org.undoCompanyLink":
            try orgStore.reloadIfLoadFailed()
            let previousOrgState = orgStore.state
            let undo = try BridgeParams.decode(OrganizationStore.CompanyLinkUndo.self, from: params)
            let undoRes = try orgStore.undoCompanyLink(undo, notify: false)
            try migrateSidebarAfterDomainRemoval(undoRes.removal, previousOrgState: previousOrgState)
            if undoRes.changed {
                NotificationCenter.default.post(name: .organizationChanged, object: nil)
            }
            return OrgResult(ok: true, companyId: undoRes.removal?.companyID, changed: undoRes.changed)

        case "org.mergeCompanies":
            try orgStore.reloadIfLoadFailed()
            let fromId = string("fromId")
            let previousOrgState = orgStore.state
            let consumedKeys = try orgStore.mergeCompanies(fromId: fromId, intoId: string("intoId"), notify: false)
            guard !consumedKeys.isEmpty else {
                return OrgResult(ok: true)
            }
            do {
                try sidebarOrder.removeCustomItemsOrThrow(consumedKeys, in: .companies, matchBareCompanyKeys: false, notify: false)
            } catch {
                try Self.rollbackOrThrow(
                    [("organization state", { try orgStore.restoreState(previousOrgState) })],
                    originalError: error
                )
            }

        case "org.setSelf":
            let isSelf = (params["isSelf"] as? Bool) ?? true
            try orgStore.setSelf(email: string("email"), isSelf: isSelf)

        case "org.hideEntity":
            let kind = string("kind")
            let key = string("key")
            let hidden = (params["hidden"] as? Bool) ?? true
            if kind == "company" {
                try orgStore.setCompanyHidden(idOrDomain: key, hidden: hidden)
            } else if kind == "person" {
                try orgStore.setPersonHidden(key: key, hidden: hidden)
            }

        case "org.addRule":
            let folder = try knownFolder(string("folderId"))
            guard let kind = OrganizationStore.FilingRule.Kind(rawValue: string("kind")) else {
                throw OrganizationError.invalidRule
            }
            let value = string("value").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { throw OrganizationError.invalidRule }
            let rule = try orgStore.addRule(folderId: folder.id, kind: kind, value: value)
            return OrgResult(ok: rule != nil, folderId: folder.id, ruleId: rule?.id)

        case "org.removeRule":
            try orgStore.removeRule(id: string("ruleId"))

        case "org.setEntityRule":
            guard let kind = OrganizationStore.FilingRule.Kind(rawValue: string("kind")) else {
                throw OrganizationError.invalidRule
            }
            let value = string("value").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { throw OrganizationError.invalidRule }
            let rawFolderID = (params["folderId"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let resolvedFolderID: String?
            if let rawFolderID, !rawFolderID.isEmpty {
                _ = try knownFolder(rawFolderID)
                resolvedFolderID = rawFolderID
            } else {
                resolvedFolderID = nil
            }
            let normRuleValue = kind == .titleContains ? value : value.lowercased()
            let applyToExisting = params["applyToExisting"] as? Bool
            let maxAffectedCount = (params["maxAffectedCount"] as? NSNumber)?.intValue
            let liveFolderIDs = Set(folders.folders.map(\.id))

            if applyToExisting == nil || resolvedFolderID == nil || (kind != .company && kind != .person) {
                let res = try orgStore.commitEntityRuleChange(
                    kind: kind,
                    value: normRuleValue,
                    folderId: resolvedFolderID,
                    autoFiledMeetingIDs: [],
                    liveFolderIDs: liveFolderIDs,
                    notify: false
                )
                let undo: OrganizationStore.EntityRuleUndo?
                if res.changed {
                    NotificationCenter.default.post(name: .organizationChanged, object: nil)
                    undo = OrganizationStore.EntityRuleUndo(
                        kind: kind,
                        value: normRuleValue,
                        previousFolderId: res.previousFolderId,
                        targetFolderId: resolvedFolderID,
                        movedMeetings: [],
                        skippedHandledIds: [],
                        previousRules: res.previousRules,
                        expectedRevision: orgStore.companyGraphRevision
                    )
                } else {
                    undo = nil
                }
                return OrgResult(ok: true, changed: res.changed, filedCount: 0, ruleUndo: undo)
            }

            let targetFolderID = resolvedFolderID!
            try orgStore.reloadIfLoadFailed()
            try ledger?.reloadIfLoadFailed()
            let snapshots = try assigner.allMeetingSnapshots()
            let matching = Self.matchingRuleMeetings(
                snapshots: snapshots,
                kind: kind,
                value: normRuleValue,
                targetFolderID: targetFolderID,
                liveFolderIDs: liveFolderIDs,
                orgStore: orgStore,
                userEmail: userEmail,
                detectedSelfEmails: detectedSelfEmails
            )
            let previousFolderID = orgStore.currentEntityRuleFolderID(
                kind: kind,
                value: normRuleValue,
                liveFolderIDs: liveFolderIDs
            )
            let previousOrgState = orgStore.state
            let previousRevision = orgStore.companyGraphRevision
            let handledKeys = Set((ledger?.handled ?? []).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            })

            if applyToExisting == true {
                let eligible = matching.filter { snap in
                    let currentLive = snap.folderID.flatMap { liveFolderIDs.contains($0) ? $0 : nil }
                    guard currentLive != targetFolderID else { return false }
                    if currentLive == nil { return true }
                    return previousFolderID != nil
                        && currentLive == previousFolderID
                        && orgStore.state.filedByRuleMeetings[snap.id] == "rule"
                }
                if let maxAffectedCount, eligible.count > maxAffectedCount {
                    return OrgResult(
                        ok: true,
                        changed: false,
                        filedCount: 0,
                        ruleUndo: nil,
                        confirmationRequired: true,
                        affectedCount: eligible.count
                    )
                }
                let movedUndo = eligible.map { snap in
                    let currentLive = snap.folderID.flatMap { liveFolderIDs.contains($0) ? $0 : nil }
                    return OrganizationStore.MovedMeetingUndo(
                        meetingId: snap.id,
                        previousFolderId: currentLive,
                        previousFiledReason: orgStore.state.filedByRuleMeetings[snap.id],
                        wasHandled: handledKeys.contains(snap.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                    )
                }
                let res = try orgStore.commitEntityRuleChange(
                    kind: kind,
                    value: normRuleValue,
                    folderId: targetFolderID,
                    autoFiledMeetingIDs: eligible.map(\.id),
                    liveFolderIDs: liveFolderIDs,
                    notify: false
                )
                guard res.changed || !eligible.isEmpty else {
                    return OrgResult(ok: true, changed: false, filedCount: 0, ruleUndo: nil)
                }
                if !eligible.isEmpty {
                    let previousAssignments = eligible.map { (meetingID: $0.id, folderID: $0.folderID) }
                    do {
                        try assigner.batchAssign(eligible.map { (meetingID: $0.id, folderID: targetFolderID) })
                    } catch {
                        try Self.rollbackOrThrow(
                            [("organization state", { try orgStore.restoreState(previousOrgState, revision: previousRevision) })],
                            originalError: error
                        )
                    }
                    if let ledger {
                        do {
                            try ledger.markHandledOrThrow(eligible.map(\.id))
                        } catch {
                            try Self.rollbackOrThrow([
                                ("meeting folders", { try assigner.batchAssign(previousAssignments) }),
                                ("organization state", { try orgStore.restoreState(previousOrgState, revision: previousRevision) }),
                            ], originalError: error)
                        }
                    }
                }
                NotificationCenter.default.post(name: .organizationChanged, object: nil)
                let undo = OrganizationStore.EntityRuleUndo(
                    kind: kind,
                    value: normRuleValue,
                    previousFolderId: res.previousFolderId,
                    targetFolderId: targetFolderID,
                    movedMeetings: movedUndo,
                    skippedHandledIds: [],
                    previousRules: res.previousRules,
                    expectedRevision: orgStore.companyGraphRevision
                )
                return OrgResult(ok: true, changed: true, filedCount: eligible.count, ruleUndo: undo)
            } else {
                let newlyHandledIDs: [String]
                if ledger != nil {
                    newlyHandledIDs = matching
                        .filter {
                            let currentLive = $0.folderID.flatMap { liveFolderIDs.contains($0) ? $0 : nil }
                            return currentLive == nil
                                && !handledKeys.contains($0.id.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
                        }
                        .map(\.id)
                } else {
                    newlyHandledIDs = []
                }
                let res = try orgStore.commitEntityRuleChange(
                    kind: kind,
                    value: normRuleValue,
                    folderId: targetFolderID,
                    autoFiledMeetingIDs: [],
                    liveFolderIDs: liveFolderIDs,
                    notify: false
                )
                guard res.changed || !newlyHandledIDs.isEmpty else {
                    return OrgResult(ok: true, changed: false, filedCount: 0, ruleUndo: nil)
                }
                if !newlyHandledIDs.isEmpty, let ledger {
                    do {
                        try ledger.markHandledOrThrow(newlyHandledIDs)
                    } catch {
                        try Self.rollbackOrThrow(
                            [("organization state", { try orgStore.restoreState(previousOrgState, revision: previousRevision) })],
                            originalError: error
                        )
                    }
                }
                NotificationCenter.default.post(name: .organizationChanged, object: nil)
                let undo = OrganizationStore.EntityRuleUndo(
                    kind: kind,
                    value: normRuleValue,
                    previousFolderId: res.previousFolderId,
                    targetFolderId: targetFolderID,
                    movedMeetings: [],
                    skippedHandledIds: newlyHandledIDs,
                    previousRules: res.previousRules,
                    expectedRevision: orgStore.companyGraphRevision
                )
                return OrgResult(ok: true, changed: true, filedCount: 0, ruleUndo: undo)
            }

        case "org.undoEntityRule":
            try folders.reloadIfLoadFailed()
            try orgStore.reloadIfLoadFailed()
            try ledger?.reloadIfLoadFailed()
            let undo = try BridgeParams.decode(OrganizationStore.EntityRuleUndo.self, from: params)
            let liveFolderIDs = Set(folders.folders.map(\.id))
            guard let expectedRevision = undo.expectedRevision,
                  expectedRevision == orgStore.companyGraphRevision,
                  orgStore.currentEntityRuleFolderID(kind: undo.kind, value: undo.value, liveFolderIDs: liveFolderIDs) == undo.targetFolderId else {
                return OrgResult(ok: true, changed: false, restoredCount: 0)
            }
            let snapshotsByID = Dictionary(
                uniqueKeysWithValues: try assigner.allMeetingSnapshots().map { ($0.id.lowercased(), $0) }
            )
            var safeReverts: [OrganizationStore.MovedMeetingUndo] = []
            var revertIDKeys: Set<String> = []
            for moved in undo.movedMeetings {
                let movedKey = moved.meetingId.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard let snap = snapshotsByID[movedKey] else { continue }
                let currentLive = snap.folderID.flatMap { liveFolderIDs.contains($0) ? $0 : nil }
                let reason = orgStore.state.filedByRuleMeetings[snap.id]
                    ?? orgStore.state.filedByRuleMeetings[moved.meetingId]
                if currentLive == undo.targetFolderId && reason == "rule" {
                    let prevIsLive = moved.previousFolderId
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .flatMap { $0.isEmpty || !liveFolderIDs.contains($0) ? nil : $0 }
                    var normalized = moved
                    normalized.meetingId = snap.id
                    if let prevIsLive {
                        normalized.previousFolderId = prevIsLive
                    } else {
                        normalized.previousFolderId = nil
                        normalized.previousFiledReason = nil
                    }
                    revertIDKeys.insert(movedKey)
                    safeReverts.append(normalized)
                }
            }
            let handledKeys = Set((ledger?.handled ?? []).map {
                $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            })
            var safeSkippedToUnmark: [String] = []
            for rawSkippedID in undo.skippedHandledIds {
                let skippedKey = rawSkippedID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard !skippedKey.isEmpty,
                      !revertIDKeys.contains(skippedKey),
                      handledKeys.contains(skippedKey),
                      let snap = snapshotsByID[skippedKey] else {
                    continue
                }
                let currentLive = snap.folderID.flatMap { liveFolderIDs.contains($0) ? $0 : nil }
                let reason = orgStore.state.filedByRuleMeetings[snap.id]
                    ?? orgStore.state.filedByRuleMeetings[rawSkippedID]
                if currentLive == nil && reason != "rule" {
                    safeSkippedToUnmark.append(snap.id)
                }
            }
            let previousOrgState = orgStore.state
            let previousRevision = orgStore.companyGraphRevision
            let restored = try orgStore.restoreEntityRuleUndo(
                undo,
                revertedMeetings: safeReverts,
                liveFolderIDs: liveFolderIDs,
                hasLedgerReverts: !safeSkippedToUnmark.isEmpty,
                notify: false
            )
            guard restored else {
                return OrgResult(ok: true, changed: false, restoredCount: 0)
            }
            let batchAssignments: [(meetingID: String, folderID: String?)] = safeReverts.map { moved in
                (meetingID: moved.meetingId, folderID: moved.previousFolderId)
            }
            if !batchAssignments.isEmpty {
                do {
                    try assigner.batchAssign(batchAssignments)
                } catch {
                    try Self.rollbackOrThrow(
                        [("organization state", { try orgStore.restoreState(previousOrgState, revision: previousRevision) })],
                        originalError: error
                    )
                }
            }
            let idsToUnmark = safeReverts.filter { !$0.wasHandled }.map(\.meetingId) + safeSkippedToUnmark
            if !idsToUnmark.isEmpty, let ledger {
                do {
                    try ledger.unmarkHandledOrThrow(idsToUnmark)
                } catch {
                    try Self.rollbackOrThrow([
                        ("meeting folders", {
                            try assigner.batchAssign(safeReverts.map { (meetingID: $0.meetingId, folderID: undo.targetFolderId) })
                        }),
                        ("organization state", { try orgStore.restoreState(previousOrgState, revision: previousRevision) }),
                    ], originalError: error)
                }
            }
            NotificationCenter.default.post(name: .organizationChanged, object: nil)
            return OrgResult(ok: true, changed: true, restoredCount: safeReverts.count)

        case "org.dismissFilingSuggestion":
            try orgStore.dismissFilingSuggestion(meetingId: string("meetingId"))

        case "org.dismissRuleOffer":
            try orgStore.dismissRuleOffer(companyId: string("companyId"))

        case "org.dismissPersonLink":
            try orgStore.dismissPersonLink(companyId: string("companyId"), email: string("email"))

        case "org.setSidebarOrder":
            guard let rawSection = params["section"] as? String,
                  let section = SidebarSection(rawValue: rawSection) else {
                throw OrganizationError.invalidSidebarOrder
            }
            let sort: SidebarSortMode?
            if let rawSort = params["sort"], !(rawSort is NSNull) {
                guard let sortString = rawSort as? String,
                      let parsed = SidebarSortMode(rawValue: sortString) else {
                    throw OrganizationError.invalidSidebarOrder
                }
                sort = parsed
            } else {
                sort = nil
            }
            let order: [String]?
            if let rawOrder = params["order"], !(rawOrder is NSNull) {
                guard let parsed = rawOrder as? [String] else {
                    throw OrganizationError.invalidSidebarOrder
                }
                order = parsed
            } else {
                order = nil
            }
            guard sort != nil || order != nil else {
                throw OrganizationError.invalidSidebarOrder
            }
            let companyCanonicalKey: ((String) -> String)? = section == .companies
                ? { raw in
                    let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    let lookup = trimmed.lowercased().hasPrefix("co_dom_")
                        ? String(trimmed.dropFirst("co_dom_".count))
                        : trimmed
                    if let record = orgStore.companyRecord(forIDOrDomain: trimmed) ?? orgStore.companyRecord(forIDOrDomain: lookup) {
                        return record.id.lowercased()
                    }
                    return SidebarOrderStore.bareCompanyKey(trimmed)
                }
                : nil
            try sidebarOrder.update(section: section, sort: sort, order: order, canonicalKey: companyCanonicalKey)
            return OrgResult(ok: true, sidebarOrder: sidebarOrder.snapshot)
        case "org.setHidden":
            guard let rawSection = params["section"] as? String,
                  let section = SidebarSection(rawValue: rawSection),
                  section == .companies || section == .people,
                  let keys = params["keys"] as? [String],
                  let hidden = params["hidden"] as? Bool else {
                throw OrganizationError.invalidSidebarOrder
            }
            let cleanedKeys = keys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
            guard !cleanedKeys.isEmpty else {
                throw OrganizationError.invalidSidebarOrder
            }
            var effectiveKeys = cleanedKeys
            if section == .companies && !hidden {
                for raw in cleanedKeys {
                    let lookup = raw.lowercased().hasPrefix("co_dom_")
                        ? String(raw.dropFirst("co_dom_".count))
                        : raw
                    if let record = orgStore.companyRecord(forIDOrDomain: raw) ?? orgStore.companyRecord(forIDOrDomain: lookup) {
                        effectiveKeys.append(record.id)
                        for domain in record.domains where !domain.isEmpty {
                            effectiveKeys.append(domain)
                            effectiveKeys.append("co_dom_\(domain)")
                        }
                    }
                }
            }
            try sidebarOrder.setHidden(effectiveKeys, in: section, hidden: hidden)
            return OrgResult(ok: true, sidebarOrder: sidebarOrder.snapshot)
        default:
            throw OrganizationError.unknownFolder
        }
        NotificationCenter.default.post(name: .organizationChanged, object: nil)
        return OrgResult(ok: true)
    }
}
