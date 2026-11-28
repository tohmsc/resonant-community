import Foundation
import SwiftData

/// Files a meeting into a folder. Real implementation writes
/// `MeetingEntry.folderID` and saves, like the Meetings tab does; tests use an
/// in-memory one.
@MainActor
protocol MeetingFolderAssigning: AnyObject {
    func assign(folderID: String?, toMeeting meetingID: String) throws
}

@MainActor
final class DataStoreMeetingFolderAssigner: MeetingFolderAssigning {
    /// Strong: the assigner lives for one request, and AppState never holds it.
    private let appState: AppState
    init(appState: AppState) { self.appState = appState }

    func assign(folderID: String?, toMeeting meetingID: String) throws {
        guard let uuid = UUID(uuidString: meetingID) else { throw OrganizationError.notAMeeting }
        var descriptor = FetchDescriptor<MeetingEntry>(predicate: #Predicate { $0.id == uuid })
        descriptor.fetchLimit = 1
        guard let meeting = appState.dataStore.fetch(descriptor).first else { throw OrganizationError.notAMeeting }
        let previous = meeting.folderID
        appState.meetingFolderStore.assign(folderID: folderID, to: meeting)
        guard appState.dataStore.saveChanges() else {
            meeting.folderID = previous // don't leave an unsaved change in the context
            throw OrganizationError.saveFailed
        }
        // Folder IDs travel in feed metadata, so refresh the feed.
        let feedManager = appState.feedManager
        Task { await feedManager.reload() }
    }
}

enum OrganizationError: LocalizedError, Equatable {
    case emptyName
    case duplicateName(String)
    case unknownFolder
    case notAMeeting
    case saveFailed
    case builtInFolder

    var errorDescription: String? {
        switch self {
        case .emptyName: "Give the folder a name."
        case .duplicateName(let name): "A folder called “\(name)” already exists."
        case .unknownFolder: "That folder no longer exists."
        case .notAMeeting: "Only meetings go in folders. Use tags for memos and dictations."
        case .saveFailed: "Couldn’t save that change. Try again."
        case .builtInFolder: "Built-in folders can’t be deleted. You can rename them."
        }
    }
}

extension WebUIBridge {

    struct FolderSummary: Encodable, Equatable {
        let id: String
        let name: String
        let count: Int
        let builtIn: Bool
    }

    struct PersonSummary: Encodable, Equatable {
        let key: String
        let name: String
        let email: String?
        let domain: String?
        let count: Int
        let lastAt: String
    }

    /// A company you meet with, from attendees' email domains. Acts as an
    /// automatic folder: every meeting with someone at that domain is in it.
    struct CompanySummary: Encodable, Equatable {
        let domain: String
        let name: String
        /// Meetings with anyone at this domain.
        let count: Int
        /// Distinct people at this domain across those meetings.
        let people: Int
        let lastAt: String
    }

    struct TagSummary: Encodable, Equatable {
        let name: String
        let count: Int
    }

    /// Adds folders (main's MeetingFolderStore), tags, people and suggestions
    /// to a snapshot. Items carry their folder in `folderIds` (0 or 1 entry).
    static func organize(_ snapshot: inout HomeSnapshot, folders: [MeetingFolder], tags: TagStore, userEmail: String?, peopleLimit: Int = 8, companyLimit: Int = 8) {
        let meetingPeople = snapshot.items.filter { $0.kind == "meeting" }.map(\.people)
        let own = OrganizationSuggester.ownDomains(userEmail: userEmail, meetings: meetingPeople)
        let peopleByItem = Dictionary(uniqueKeysWithValues: snapshot.items.map { ($0.id, $0.people) })
        let liveFolderIDs = Set(folders.map(\.id))

        for index in snapshot.items.indices {
            // Drop assignments to folders that were deleted.
            snapshot.items[index].folderIds = snapshot.items[index].folderIds.filter(liveFolderIDs.contains)
            snapshot.items[index].tags = tags.tags(for: snapshot.items[index].id)
        }
        let members = folders.enumerated().map { offset, folder in
            OrganizationSuggester.FolderMembers(
                id: folder.id, name: folder.name, order: offset,
                itemIDs: snapshot.items.filter { $0.folderIds.contains(folder.id) }.map(\.id)
            )
        }
        for index in snapshot.items.indices where snapshot.items[index].kind == "meeting" && snapshot.items[index].folderIds.isEmpty {
            snapshot.items[index].suggestions = OrganizationSuggester.suggestions(
                forItem: snapshot.items[index].id,
                people: snapshot.items[index].people,
                folders: members,
                peopleByItem: peopleByItem,
                ownDomains: own
            )
        }

        snapshot.folders = zip(folders, members).map { folder, m in
            FolderSummary(id: folder.id, name: folder.name, count: m.itemIDs.count, builtIn: folder.isBuiltIn)
        }
        snapshot.tags = tags.allTags().map { TagSummary(name: $0.name, count: $0.count) }
        snapshot.people = people(in: snapshot.items, excludingEmail: userEmail, limit: peopleLimit)
        snapshot.companies = companies(in: snapshot.items, ownDomains: own, limit: companyLimit)
    }

    /// Companies you meet with, most meetings first, then most recent. Personal
    /// mail domains and your own company's domain never count.
    static func companies(in items: [Item], ownDomains own: Set<String>, limit: Int) -> [CompanySummary] {
        var byDomain: [String: (count: Int, people: Set<String>, last: String)] = [:]
        for item in items where item.kind == "meeting" {
            let people = Set(item.people)
            for domain in OrganizationSuggester.companyDomains(Array(people), own: own) {
                var entry = byDomain[domain] ?? (0, [], item.date)
                entry.count += 1
                for p in people where p.domain == domain && !p.key.isEmpty { entry.people.insert(p.key) }
                if item.date > entry.last { entry.last = item.date }
                byDomain[domain] = entry
            }
        }
        return byDomain
            .sorted { $0.value.count != $1.value.count ? $0.value.count > $1.value.count : $0.value.last > $1.value.last }
            .prefix(limit)
            .map { CompanySummary(domain: $0.key, name: OrganizationSuggester.companyName(forDomain: $0.key), count: $0.value.count, people: $0.value.people.count, lastAt: $0.value.last) }
    }

    /// Everyone you've met with, most meetings first, then most recent.
    static func people(in items: [Item], excludingEmail userEmail: String?, limit: Int) -> [PersonSummary] {
        let me = userEmail?.lowercased()
        var byKey: [String: (person: MeetingPerson, count: Int, last: String)] = [:]
        for item in items where item.kind == "meeting" {
            for p in Set(item.people) where !p.key.isEmpty && p.email?.lowercased() != me {
                if var entry = byKey[p.key] {
                    entry.count += 1
                    if item.date > entry.last { entry.last = item.date }
                    if entry.person.name == nil, p.name != nil { entry.person = p }
                    byKey[p.key] = entry
                } else {
                    byKey[p.key] = (p, 1, item.date)
                }
            }
        }
        return byKey.values
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.last > $1.last }
            .prefix(limit)
            .map { PersonSummary(key: $0.person.key, name: $0.person.displayName, email: $0.person.email, domain: $0.person.domain, count: $0.count, lastAt: $0.last) }
    }

    struct OrgResult: Encodable {
        let ok: Bool
        var folderId: String? = nil
    }

    struct AutoTagResult: Encodable, Equatable {
        let ok: Bool
        let tags: [String]
    }

    func handleOrganization(method: String, params: [String: Any]) throws -> any Encodable {
        let appState = try requireAppState()
        if method == RPCMethod.orgAutoTag.rawValue {
            return try handleAutoTag(params: params, appState: appState)
        }
        let result = try Self.applyOrganization(
            method: method, params: params,
            folders: appState.meetingFolderStore,
            assigner: DataStoreMeetingFolderAssigner(appState: appState),
            tags: TagStore.shared
        )
        // A folder you set or cleared by hand is final: auto-filing leaves that meeting alone.
        if method == RPCMethod.orgAddToFolder.rawValue || method == RPCMethod.orgRemoveFromFolder.rawValue || method == RPCMethod.orgCreateFolder.rawValue,
           let itemID = params["itemId"] as? String, !itemID.isEmpty {
            MeetingAutoFileLedger.shared.markHandled([itemID])
        }
        return result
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
            tags.setTags(combined, for: itemId)
        }
        return AutoTagResult(ok: true, tags: tags.tags(for: itemId))
    }

    /// The org.* methods, separated from the bridge so tests can drive them.
    static func applyOrganization(
        method: String,
        params: [String: Any],
        folders: MeetingFolderStore,
        assigner: MeetingFolderAssigning,
        tags: TagStore
    ) throws -> OrgResult {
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
            guard let folder = folders.folder(for: id) else { throw OrganizationError.unknownFolder }
            return folder
        }

        switch method {
        case "org.createFolder":
            let folder = folders.addFolder(name: try validName(string("name")))
            if let itemID = params["itemId"] as? String {
                do {
                    try assigner.assign(folderID: folder.id, toMeeting: itemID)
                } catch {
                    // All or nothing: don't leave an empty folder whose name
                    // then blocks the retry as a duplicate.
                    folders.deleteFolder(id: folder.id)
                    throw error
                }
            }
            NotificationCenter.default.post(name: .organizationChanged, object: nil)
            return OrgResult(ok: true, folderId: folder.id)
        case "org.renameFolder":
            let folder = try knownFolder(string("folderId"))
            folders.updateFolder(id: folder.id, name: try validName(string("name"), excluding: folder.id))
        case "org.deleteFolder":
            let folder = try knownFolder(string("folderId"))
            guard !folder.isBuiltIn else { throw OrganizationError.builtInFolder }
            folders.deleteFolder(id: folder.id)
        case "org.addToFolder":
            let folder = try knownFolder(string("folderId"))
            try assigner.assign(folderID: folder.id, toMeeting: string("itemId"))
        case "org.removeFromFolder":
            try assigner.assign(folderID: nil, toMeeting: string("itemId"))
        case "org.setTags":
            tags.setTags(params["tags"] as? [String] ?? [], for: string("itemId"))
        default:
            throw OrganizationError.unknownFolder
        }
        if method != "org.setTags" {
            NotificationCenter.default.post(name: .organizationChanged, object: nil)
        }
        return OrgResult(ok: true)
    }
}
