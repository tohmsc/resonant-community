import Foundation

/// Automatically files meetings into a project **only** when a high-confidence
/// deterministic signal exists:
/// 1. An explicit filing rule (`person` > `company` > `series` > `titleContains`).
/// 2. Recurring calendar series inheritance (an earlier meeting with the same
///    `calendarEventID` is already in a project).
///
/// Each meeting is considered once via `MeetingAutoFileLedger`, so moving or
/// removing a meeting by hand is never undone automatically.
enum MeetingAutoFiler {
    struct Candidate: Equatable {
        let itemID: String
        let title: String
        let date: String
        let calendarEventID: String?
        let people: [MeetingPerson]
        let folderID: String?

        init(
            itemID: String,
            title: String = "",
            date: String = "",
            calendarEventID: String? = nil,
            people: [MeetingPerson],
            folderID: String?
        ) {
            self.itemID = itemID
            self.title = title
            self.date = date
            self.calendarEventID = calendarEventID
            self.people = people
            self.folderID = folderID
        }
    }

    struct Folder: Equatable {
        let id: String
        let name: String
    }

    struct Rule: Equatable {
        let id: String
        let folderID: String
        let kind: OrganizationStore.FilingRule.Kind
        let value: String
    }

    struct PlannedFile: Equatable {
        let itemID: String
        let folderID: String
        /// `"rule"` or `"series"`
        let reason: String
    }

    static func plan(
        meetings: [Candidate],
        folders: [Folder],
        rules: [Rule],
        companyByEmail: [String: OrganizationStore.ResolvedCompany] = [:],
        excludedCompanyEmails: Set<String> = [],
        ownDomains own: Set<String>,
        handled: Set<String>,
        canonicalPersonKey: (String) -> String = { $0 }
    ) -> [PlannedFile] {
        let liveFolderIDs = Set(folders.map(\.id))
        guard !liveFolderIDs.isEmpty else { return [] }

        let activeRules = rules.filter { liveFolderIDs.contains($0.folderID) }

        // Group filed meetings per recurring calendar series to inherit only from
        // a strictly earlier filed occurrence (avoiding back-filing historical meetings).
        var seriesFiledByEvent: [String: [(date: String, folderID: String)]] = [:]
        for meeting in meetings {
            guard let fid = meeting.folderID, liveFolderIDs.contains(fid),
                  let eventID = normalizedEventID(meeting.calendarEventID) else { continue }
            seriesFiledByEvent[eventID, default: []].append((date: meeting.date, folderID: fid))
        }
        for key in seriesFiledByEvent.keys {
            seriesFiledByEvent[key]?.sort { $0.date < $1.date }
        }

        let personRules = activeRules.filter { $0.kind == .person }
        let companyRules = activeRules.filter { $0.kind == .company }
        let seriesRules = activeRules.filter { $0.kind == .series }
        let titleRules = activeRules.filter { $0.kind == .titleContains }

        let handledKeys = Set(handled.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        var out: [PlannedFile] = []
        for meeting in meetings
            where meeting.folderID == nil && !handledKeys.contains(meeting.itemID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) {
            if let folderID = matchRule(
                meeting: meeting,
                personRules: personRules,
                companyRules: companyRules,
                seriesRules: seriesRules,
                titleRules: titleRules,
                companyByEmail: companyByEmail,
                excludedCompanyEmails: excludedCompanyEmails,
                ownDomains: own,
                canonicalPersonKey: canonicalPersonKey
            ) {
                out.append(PlannedFile(itemID: meeting.itemID, folderID: folderID, reason: "rule"))
                continue
            }

            if let eventID = normalizedEventID(meeting.calendarEventID),
               let candidates = seriesFiledByEvent[eventID] {
                let earlier = candidates.last { entry in
                    meeting.date.isEmpty || entry.date.isEmpty || entry.date < meeting.date
                }
                if let earlier {
                    out.append(PlannedFile(itemID: meeting.itemID, folderID: earlier.folderID, reason: "series"))
                }
            }
        }
        return out
    }

    private static func matchRule(
        meeting: Candidate,
        personRules: [Rule],
        companyRules: [Rule],
        seriesRules: [Rule],
        titleRules: [Rule],
        companyByEmail: [String: OrganizationStore.ResolvedCompany],
        excludedCompanyEmails: Set<String>,
        ownDomains: Set<String>,
        canonicalPersonKey: (String) -> String
    ) -> String? {
        if !personRules.isEmpty {
            let keys = Set(meeting.people.flatMap { person -> [String] in
                var list: [String] = []
                if !person.key.isEmpty {
                    let k = person.key.lowercased()
                    list.append(k)
                    list.append(canonicalPersonKey(k).lowercased())
                }
                if let email = person.email?.lowercased() {
                    list.append(email)
                    list.append(canonicalPersonKey(email).lowercased())
                }
                return list
            })
            if let hit = personRules.first(where: {
                let normRule = $0.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                return keys.contains(normRule) || keys.contains(canonicalPersonKey(normRule).lowercased())
            }) {
                return hit.folderID
            }
        }

        if !companyRules.isEmpty {
            var identifiers: Set<String> = []
            for person in meeting.people {
                let email = person.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if let email, let resolved = companyByEmail[email] {
                    identifiers.insert(resolved.id.lowercased())
                    for d in resolved.domains {
                        let dl = d.lowercased()
                        identifiers.insert(dl)
                        identifiers.insert(OrganizationStore.implicitCompanyID(forDomain: dl).lowercased())
                    }
                } else if let email, excludedCompanyEmails.contains(email) {
                    continue
                } else if let domain = person.domain?.lowercased(),
                          !OrganizationStore.isGenericDomain(domain),
                          !ownDomains.contains(domain) {
                    identifiers.insert(domain)
                    identifiers.insert(OrganizationStore.implicitCompanyID(forDomain: domain).lowercased())
                }
            }
            if let hit = companyRules.first(where: { identifiers.contains($0.value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) }) {
                return hit.folderID
            }
        }

        if !seriesRules.isEmpty, let eventID = normalizedEventID(meeting.calendarEventID) {
            if let hit = seriesRules.first(where: { normalizedEventID($0.value) == eventID }) {
                return hit.folderID
            }
        }

        if !titleRules.isEmpty, !meeting.title.isEmpty {
            if let hit = titleRules.first(where: {
                let needle = $0.value.trimmingCharacters(in: .whitespacesAndNewlines)
                return !needle.isEmpty && meeting.title.localizedCaseInsensitiveContains(needle)
            }) {
                return hit.folderID
            }
        }

        return nil
    }

    private static func normalizedEventID(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

/// The meetings auto-filing has already handled, on disk.
@MainActor
final class MeetingAutoFileLedger {
    static let shared = MeetingAutoFileLedger()

    private(set) var handled: Set<String> = []
    private let url: URL
    private var loadFailed = false

    init(storageURL: URL? = nil) {
        url = storageURL ?? AppSupportPaths.resonantRoot().appendingPathComponent("meeting-autofile.json")
        switch JSONStoreIO.read([String].self, from: url) {
        case .loaded(let ids):
            handled = Set(ids)
            loadFailed = false
        case .missing:
            handled = []
            loadFailed = false
        case .failed(let error):
            NSLog("Resonant: could not read auto-file ledger: \(error.localizedDescription)")
            handled = []
            loadFailed = true
        }
    }

    func reloadIfLoadFailed() throws {
        try ensureLoadedForWrite()
    }

    private func ensureLoadedForWrite() throws {
        guard loadFailed else { return }
        switch JSONStoreIO.read([String].self, from: url) {
        case .loaded(let ids):
            handled = Set(ids)
            loadFailed = false
        case .missing:
            handled = []
            loadFailed = false
        case .failed(let error):
            NSLog("Resonant: refusing to overwrite unreadable auto-file ledger: \(error.localizedDescription)")
            throw OrganizationError.saveFailed
        }
    }

    func markHandled(_ ids: [String]) {
        try? markHandledOrThrow(ids)
    }

    func markHandledOrThrow(_ ids: [String]) throws {
        let normalized = ids
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !normalized.isEmpty else { return }
        try ensureLoadedForWrite()
        var next = handled
        next.formUnion(normalized)
        guard next != handled else { return }
        try persist(next)
        handled = next
    }

    func restoreHandled(_ previous: Set<String>) throws {
        guard previous != handled else { return }
        try persist(previous)
        handled = previous
    }

    func unmarkHandledOrThrow(_ ids: [String]) throws {
        let normalized = Set(
            ids
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        guard !normalized.isEmpty else { return }
        try ensureLoadedForWrite()
        let next = handled.filter {
            !normalized.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        }
        guard next != handled else { return }
        try persist(next)
        handled = next
    }

    private func persist(_ candidate: Set<String>) throws {
        guard !loadFailed else { throw OrganizationError.saveFailed }
        do {
            let data = try JSONEncoder().encode(candidate.sorted())
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: url, options: [.atomic])
        } catch {
            NSLog("Resonant: could not save auto-file ledger: \(error.localizedDescription)")
            throw OrganizationError.saveFailed
        }
    }
}
