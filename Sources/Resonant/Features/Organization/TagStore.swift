import Foundation

/// Tags for meetings, memos and dictations.
///
/// Folders are main's `MeetingFolderStore` + `MeetingEntry.folderID` (one per
/// meeting); tags are the extra layer. Kept in `item-tags.json` beside the other
/// Resonant files, keyed by feed item ID, so nothing migrates the database.
@MainActor
final class TagStore {

    private(set) var tagsByItem: [String: [String]]
    private let fileURL: URL?
    var onChange: (() -> Void)?

    /// `fileURL == nil` keeps everything in memory (tests).
    init(fileURL: URL?) {
        self.fileURL = fileURL
        if let fileURL, let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode([String: [String]].self, from: data) {
            tagsByItem = decoded
        } else {
            tagsByItem = [:]
        }
    }

    static let shared: TagStore = {
        let store = TagStore(fileURL: AppSupportPaths.resonantRoot().appendingPathComponent("item-tags.json"))
        store.onChange = { NotificationCenter.default.post(name: .organizationChanged, object: nil) }
        return store
    }()

    /// Replaces an item's tags. Trims, drops a leading "#", collapses spaces and
    /// de-duplicates case-insensitively, keeping the spelling a tag already has
    /// elsewhere so "Hiring" and "hiring" stay one tag.
    func setTags(_ rawTags: [String], for itemID: String) {
        let known = allTags().map(\.name)
        var result: [String] = []
        for raw in rawTags {
            var tag = Self.clean(raw)
            while tag.hasPrefix("#") { tag.removeFirst() }
            tag = Self.clean(tag)
            guard !tag.isEmpty, tag.count <= 40 else { continue }
            if let existing = known.first(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) { tag = existing }
            if !result.contains(where: { $0.caseInsensitiveCompare(tag) == .orderedSame }) { result.append(tag) }
        }
        tagsByItem[itemID] = result.isEmpty ? nil : result
        save()
    }

    func tags(for itemID: String) -> [String] { tagsByItem[itemID] ?? [] }

    /// Every tag in use, most used first, then alphabetical.
    func allTags() -> [(name: String, count: Int)] {
        var counts: [String: Int] = [:]
        for tags in tagsByItem.values { for tag in tags { counts[tag, default: 0] += 1 } }
        return counts.map { ($0.key, $0.value) }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }
    }

    private func save() {
        onChange?()
        guard let fileURL else { return }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(tagsByItem).write(to: fileURL, options: [.atomic])
        } catch {
            NSLog("Resonant: could not save tags: \(error.localizedDescription)")
        }
    }

    private static func clean(_ s: String) -> String {
        s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

extension Notification.Name {
    static let organizationChanged = Notification.Name("ResonantOrganizationChanged")
}
