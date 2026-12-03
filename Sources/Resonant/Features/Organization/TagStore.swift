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
    private var loadFailed = false
    var onChange: (() -> Void)?

    /// `fileURL == nil` keeps everything in memory (tests).
    init(fileURL: URL?) {
        self.fileURL = fileURL
        if let fileURL {
            switch JSONStoreIO.read([String: [String]].self, from: fileURL) {
            case .loaded(let decoded):
                tagsByItem = decoded
                loadFailed = false
            case .missing:
                tagsByItem = [:]
                loadFailed = false
            case .failed(let error):
                NSLog("Resonant: could not read tags: \(error.localizedDescription)")
                tagsByItem = [:]
                loadFailed = true
            }
        } else {
            tagsByItem = [:]
            loadFailed = false
        }
    }

    /// Reloads tags from disk if the initial read failed, allowing callers to
    /// recover once file permissions or JSON corruption are repaired.
    func reloadIfLoadFailed() throws {
        guard loadFailed, let fileURL else { return }
        switch JSONStoreIO.read([String: [String]].self, from: fileURL) {
        case .loaded(let decoded):
            tagsByItem = decoded
            loadFailed = false
        case .missing:
            tagsByItem = [:]
            loadFailed = false
        case .failed(let error):
            NSLog("Resonant: refusing to overwrite unreadable tags: \(error.localizedDescription)")
            throw OrganizationError.saveFailed
        }
    }

    private func ensureLoadedForWrite() throws {
        try reloadIfLoadFailed()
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
        try? setTagsOrThrow(rawTags, for: itemID)
    }

    /// Throwing variant that persists before publishing in-memory state.
    func setTagsOrThrow(_ rawTags: [String], for itemID: String, notify: Bool = true) throws {
        try ensureLoadedForWrite()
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
        var next = tagsByItem
        next[itemID] = result.isEmpty ? nil : result
        try commit(next, notify: notify)
    }

    func tags(for itemID: String) -> [String] { tagsByItem[itemID] ?? [] }

    /// Renames `oldName` across all items, merging case-insensitively with any
    /// existing spelling of `newName`.
    func renameTag(from oldName: String, to newName: String) {
        try? renameTagOrThrow(from: oldName, to: newName)
    }

    /// Throwing variant that persists before publishing in-memory state.
    func renameTagOrThrow(from oldName: String, to newName: String, notify: Bool = true) throws {
        let oldClean = Self.normalizedTagName(oldName)
        var target = Self.normalizedTagName(newName)
        guard !oldClean.isEmpty, !target.isEmpty, target.count <= 40 else { return }
        try ensureLoadedForWrite()
        if let existing = allTags().map(\.name).first(where: {
            $0.caseInsensitiveCompare(target) == .orderedSame && $0.caseInsensitiveCompare(oldClean) != .orderedSame
        }) {
            target = existing
        }
        var next = tagsByItem
        var changed = false
        for (itemID, existingTags) in next {
            guard existingTags.contains(where: { $0.caseInsensitiveCompare(oldClean) == .orderedSame }) else { continue }
            var rebuilt: [String] = []
            for t in existingTags {
                let candidate = t.caseInsensitiveCompare(oldClean) == .orderedSame ? target : t
                if !rebuilt.contains(where: { $0.caseInsensitiveCompare(candidate) == .orderedSame }) {
                    rebuilt.append(candidate)
                }
            }
            if rebuilt != existingTags {
                next[itemID] = rebuilt.isEmpty ? nil : rebuilt
                changed = true
            }
        }
        if changed {
            try commit(next, notify: notify)
        }
    }

    /// Removes `tagName` from every item (items themselves stay intact).
    func deleteTag(name tagName: String) {
        _ = try? deleteTagOrThrow(name: tagName)
    }

    /// Takes a tag off every item that has it. Returns whether anything changed.
    @discardableResult
    func deleteTag(_ name: String) throws -> Bool {
        try deleteTagOrThrow(name: name)
    }

    /// Throwing variant that persists before publishing in-memory state.
    @discardableResult
    func deleteTagOrThrow(name tagName: String, notify: Bool = true) throws -> Bool {
        let target = Self.normalizedTagName(tagName)
        guard !target.isEmpty else { return false }
        try ensureLoadedForWrite()
        var next = tagsByItem
        var changed = false
        for (itemID, existingTags) in next {
            let filtered = existingTags.filter { $0.caseInsensitiveCompare(target) != .orderedSame }
            if filtered.count != existingTags.count {
                next[itemID] = filtered.isEmpty ? nil : filtered
                changed = true
            }
        }
        guard changed else { return false }
        try commit(next, notify: notify)
        return true
    }

    private static func normalizedTagName(_ raw: String) -> String {
        var tag = clean(raw)
        while tag.hasPrefix("#") { tag.removeFirst() }
        return clean(tag)
    }

    /// Every tag in use, most used first, then alphabetical.
    func allTags() -> [(name: String, count: Int)] {
        var counts: [String: Int] = [:]
        for tags in tagsByItem.values { for tag in tags { counts[tag, default: 0] += 1 } }
        return counts.map { ($0.key, $0.value) }
            .sorted { $0.1 != $1.1 ? $0.1 > $1.1 : $0.0.localizedCaseInsensitiveCompare($1.0) == .orderedAscending }
    }

    private func persist(_ candidate: [String: [String]]) throws {
        guard let fileURL else { return }
        guard !loadFailed else { throw OrganizationError.saveFailed }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(candidate).write(to: fileURL, options: [.atomic])
        } catch {
            NSLog("Resonant: could not save tags: \(error.localizedDescription)")
            throw OrganizationError.saveFailed
        }
    }

    private func commit(_ candidate: [String: [String]], notify: Bool = true) throws {
        guard candidate != tagsByItem else { return }
        try persist(candidate)
        tagsByItem = candidate
        if notify { onChange?() }
    }

    private static func clean(_ s: String) -> String {
        s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }
}

extension Notification.Name {
    static let organizationChanged = Notification.Name("ResonantOrganizationChanged")
}
