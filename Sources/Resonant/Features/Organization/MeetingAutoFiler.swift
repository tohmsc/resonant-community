import Foundation

/// Files meetings into the folder named after a company in them: once a
/// "Speedinvest" folder exists, every meeting with someone from
/// speedinvest.com goes there without asking.
///
/// Each meeting is considered once. The ledger remembers it, so a meeting you
/// take out of a folder, or move elsewhere, is never put back.
enum MeetingAutoFiler {
    struct Candidate: Equatable {
        let itemID: String
        let people: [MeetingPerson]
        let folderID: String?
    }

    struct Folder: Equatable {
        let id: String
        let name: String
    }

    /// Meeting → folder for every unfiled, not-yet-handled meeting whose
    /// company has a folder of the same name. With several such companies,
    /// the one with most people in the meeting wins (then the name).
    static func plan(
        meetings: [Candidate],
        folders: [Folder],
        ownDomains own: Set<String>,
        handled: Set<String>
    ) -> [(itemID: String, folderID: String)] {
        var folderByName: [String: String] = [:]
        for f in folders {
            let key = f.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if folderByName[key] == nil { folderByName[key] = f.id }
        }
        guard !folderByName.isEmpty else { return [] }

        var out: [(itemID: String, folderID: String)] = []
        for m in meetings where m.folderID == nil && !handled.contains(m.itemID) {
            var counts: [String: Int] = [:]
            for p in m.people { if let d = p.domain { counts[d, default: 0] += 1 } }
            let match = OrganizationSuggester.companyDomains(m.people, own: own)
                .compactMap { d -> (name: String, count: Int, folderID: String)? in
                    let name = OrganizationSuggester.companyName(forDomain: d)
                    guard let id = folderByName[name.lowercased()] else { return nil }
                    return (name, counts[d] ?? 0, id)
                }
                .sorted { $0.count != $1.count ? $0.count > $1.count : $0.name < $1.name }
                .first
            if let match { out.append((m.itemID, match.folderID)) }
        }
        return out
    }
}

/// The meetings auto-filing has already handled, on disk.
final class MeetingAutoFileLedger {
    static let shared = MeetingAutoFileLedger()

    private(set) var handled: Set<String> = []
    private let url: URL

    init(storageURL: URL? = nil) {
        url = storageURL ?? AppSupportPaths.resonantRoot().appendingPathComponent("meeting-autofile.json")
        if let data = try? Data(contentsOf: url), let ids = try? JSONDecoder().decode([String].self, from: data) {
            handled = Set(ids)
        }
    }

    func markHandled(_ ids: [String]) {
        let before = handled.count
        handled.formUnion(ids)
        guard handled.count != before, let data = try? JSONEncoder().encode(handled.sorted()) else { return }
        try? data.write(to: url, options: .atomic)
    }
}
