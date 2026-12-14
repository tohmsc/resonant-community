import Foundation

/// Sidebar sections whose ordering the user can customize.
enum SidebarSection: String, Codable, CaseIterable, Sendable {
    case folders
    case companies
    case people
    case tags
}

/// Sort modes available for sidebar library sections.
enum SidebarSortMode: String, Codable, CaseIterable, Sendable {
    case az
    case recent
    case count
    case custom
}

/// Persisted sort preference and manual drag-and-drop order for sidebar sections.
///
/// Kept in `sidebar-order.json` beside `item-tags.json` and `meeting-folders.json`.
/// Folders and companies default to A–Z; people and tags default to most used /
/// most meetings. Dragging a folder or company switches that section to `.custom`.
struct SidebarOrderSnapshot: Codable, Equatable, Sendable {

    struct SortModes: Codable, Equatable, Sendable {
        var folders: SidebarSortMode
        var companies: SidebarSortMode
        var people: SidebarSortMode
        var tags: SidebarSortMode

        static let `default` = SortModes(
            folders: .az,
            companies: .az,
            people: .count,
            tags: .count
        )

        init(
            folders: SidebarSortMode = .az,
            companies: SidebarSortMode = .az,
            people: SidebarSortMode = .count,
            tags: SidebarSortMode = .count
        ) {
            self.folders = folders
            self.companies = companies
            self.people = people
            self.tags = tags
        }

        private enum CodingKeys: String, CodingKey {
            case folders, companies, people, tags
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            folders = try container.decodeIfPresent(SidebarSortMode.self, forKey: .folders) ?? .az
            companies = try container.decodeIfPresent(SidebarSortMode.self, forKey: .companies) ?? .az
            people = try container.decodeIfPresent(SidebarSortMode.self, forKey: .people) ?? .count
            tags = try container.decodeIfPresent(SidebarSortMode.self, forKey: .tags) ?? .count
        }

        subscript(_ section: SidebarSection) -> SidebarSortMode {
            get {
                switch section {
                case .folders: folders
                case .companies: companies
                case .people: people
                case .tags: tags
                }
            }
            set {
                switch section {
                case .folders: folders = newValue
                case .companies: companies = newValue
                case .people: people = newValue
                case .tags: tags = newValue
                }
            }
        }
    }

    struct CustomOrders: Codable, Equatable, Sendable {
        var folders: [String]
        var companies: [String]
        var people: [String]
        var tags: [String]

        static let empty = CustomOrders(folders: [], companies: [], people: [], tags: [])

        init(
            folders: [String] = [],
            companies: [String] = [],
            people: [String] = [],
            tags: [String] = []
        ) {
            self.folders = folders
            self.companies = companies
            self.people = people
            self.tags = tags
        }

        private enum CodingKeys: String, CodingKey {
            case folders, companies, people, tags
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            folders = try container.decodeIfPresent([String].self, forKey: .folders) ?? []
            companies = try container.decodeIfPresent([String].self, forKey: .companies) ?? []
            people = try container.decodeIfPresent([String].self, forKey: .people) ?? []
            tags = try container.decodeIfPresent([String].self, forKey: .tags) ?? []
        }

        subscript(_ section: SidebarSection) -> [String] {
            get {
                switch section {
                case .folders: folders
                case .companies: companies
                case .people: people
                case .tags: tags
                }
            }
            set {
                switch section {
                case .folders: folders = newValue
                case .companies: companies = newValue
                case .people: people = newValue
                case .tags: tags = newValue
                }
            }
        }
    }

    /// Companies (by domain) and people (by key) hidden from the sidebar.
    /// They come back from the section's right-click menu.
    struct HiddenItems: Codable, Equatable, Sendable {
        var companies: [String]
        var people: [String]

        static let empty = HiddenItems(companies: [], people: [])

        init(companies: [String] = [], people: [String] = []) {
            self.companies = companies
            self.people = people
        }

        private enum CodingKeys: String, CodingKey {
            case companies, people
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            companies = try container.decodeIfPresent([String].self, forKey: .companies) ?? []
            people = try container.decodeIfPresent([String].self, forKey: .people) ?? []
        }

        /// Only companies and people can be hidden.
        subscript(_ section: SidebarSection) -> [String]? {
            switch section {
            case .companies: companies
            case .people: people
            case .folders, .tags: nil
            }
        }
    }

    var sort: SortModes
    var customOrder: CustomOrders
    var hidden: HiddenItems

    static let `default` = SidebarOrderSnapshot(sort: .default, customOrder: .empty, hidden: .empty)

    init(sort: SortModes = .default, customOrder: CustomOrders = .empty, hidden: HiddenItems = .empty) {
        self.sort = sort
        self.customOrder = customOrder
        self.hidden = hidden
    }

    private enum CodingKeys: String, CodingKey {
        case sort, customOrder, hidden
    }

    init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        sort = try container.decodeIfPresent(SortModes.self, forKey: .sort) ?? .default
        customOrder = try container.decodeIfPresent(CustomOrders.self, forKey: .customOrder) ?? .empty
        hidden = try container.decodeIfPresent(HiddenItems.self, forKey: .hidden) ?? .empty
    }
}

@MainActor
final class SidebarOrderStore {

    private(set) var snapshot: SidebarOrderSnapshot
    private let fileURL: URL?
    private var loadFailed = false
    var onChange: (() -> Void)?

    /// `fileURL == nil` keeps everything in memory (tests).
    init(fileURL: URL?) {
        self.fileURL = fileURL
        if let fileURL {
            switch JSONStoreIO.read(SidebarOrderSnapshot.self, from: fileURL) {
            case .loaded(let decoded):
                snapshot = decoded
                loadFailed = false
            case .missing:
                snapshot = .default
                loadFailed = false
            case .failed(let error):
                NSLog("Resonant: could not read sidebar order: \(error.localizedDescription)")
                snapshot = .default
                loadFailed = true
            }
        } else {
            snapshot = .default
            loadFailed = false
        }
    }

    /// Reloads sidebar order from disk if the initial read failed, allowing callers
    /// to recover once file permissions or JSON corruption are repaired.
    func reloadIfLoadFailed() throws {
        guard loadFailed, let fileURL else { return }
        switch JSONStoreIO.read(SidebarOrderSnapshot.self, from: fileURL) {
        case .loaded(let decoded):
            snapshot = decoded
            loadFailed = false
        case .missing:
            snapshot = .default
            loadFailed = false
        case .failed(let error):
            NSLog("Resonant: refusing to overwrite unreadable sidebar order: \(error.localizedDescription)")
            throw OrganizationError.saveFailed
        }
    }

    private func ensureLoadedForWrite() throws {
        try reloadIfLoadFailed()
    }

    static let shared: SidebarOrderStore = {
        let store = SidebarOrderStore(fileURL: AppSupportPaths.resonantRoot().appendingPathComponent("sidebar-order.json"))
        store.onChange = { NotificationCenter.default.post(name: .organizationChanged, object: nil) }
        return store
    }()

    /// Updates a section's sort mode and/or custom item order.
    ///
    /// Passing `order` without `sort` switches the section to `.custom`.
    /// Switching to `.az`, `.recent`, or `.count` preserves any previously
    /// saved `customOrder` so switching back to `.custom` restores it.
    /// Writes to disk before mutating in-memory state so a failed write
    /// never publishes an unpersisted order or blocks a subsequent retry.
    func update(
        section: SidebarSection,
        sort: SidebarSortMode?,
        order: [String]?,
        canonicalKey: ((String) -> String)? = nil
    ) throws {
        try ensureLoadedForWrite()
        var next = snapshot
        if let order {
            let sectionHidden = snapshot.hidden[section] ?? []
            next.customOrder[section] = Self.keepingHidden(
                Self.deduplicated(order),
                previous: snapshot.customOrder[section],
                hidden: Set(sectionHidden),
                companyKeys: section == .companies,
                canonicalKey: canonicalKey
            )
            next.sort[section] = sort ?? .custom
        } else if let sort {
            next.sort[section] = sort
        } else {
            return
        }
        guard next != snapshot else { return }
        try persist(next)
        snapshot = next
        onChange?()
    }

    /// Normalizes legacy bare-domain (`acme.com`) and implicit (`co_dom_acme.com`) company keys
    /// for cross-representation matching without altering custom company IDs.
    nonisolated static func bareCompanyKey(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.hasPrefix("co_dom_") {
            return String(lower.dropFirst("co_dom_".count))
        }
        return lower
    }

    /// Hides or shows companies or people in the sidebar.
    func setHidden(_ keys: [String], in section: SidebarSection, hidden: Bool) throws {
        let cleaned = Self.deduplicated(keys)
        guard !cleaned.isEmpty, section == .companies || section == .people else {
            throw OrganizationError.invalidSidebarOrder
        }
        try ensureLoadedForWrite()
        let current = snapshot.hidden[section] ?? []
        let updated: [String]
        if hidden {
            if section == .companies {
                var existingKeys = Set(current.map { $0.lowercased() })
                var existingBare = Set(current.map { Self.bareCompanyKey($0) })
                var merged = current
                for key in cleaned {
                    let lower = key.lowercased()
                    let bare = Self.bareCompanyKey(key)
                    guard !existingKeys.contains(lower) && !existingBare.contains(bare) else { continue }
                    existingKeys.insert(lower)
                    existingBare.insert(bare)
                    merged.append(key)
                }
                updated = merged
            } else {
                var existingLower = Set(current.map { $0.lowercased() })
                var merged = current
                for key in cleaned {
                    let lower = key.lowercased()
                    guard existingLower.insert(lower).inserted else { continue }
                    merged.append(key)
                }
                updated = merged
            }
        } else {
            let removingLower = Set(cleaned.map { $0.lowercased() })
            if section == .companies {
                let removingBare = Set(cleaned.map { Self.bareCompanyKey($0) })
                updated = current.filter { item in
                    !removingLower.contains(item.lowercased()) && !removingBare.contains(Self.bareCompanyKey(item))
                }
            } else {
                updated = current.filter { !removingLower.contains($0.lowercased()) }
            }
        }
        var next = snapshot
        switch section {
        case .companies: next.hidden.companies = updated
        case .people: next.hidden.people = updated
        case .folders, .tags: return
        }
        guard next != snapshot else { return }
        try persist(next)
        snapshot = next
        onChange?()
    }

    func restoreSnapshot(_ previous: SidebarOrderSnapshot, notify: Bool = false) throws {
        try ensureLoadedForWrite()
        guard previous != snapshot else { return }
        try persist(previous)
        snapshot = previous
        if notify { onChange?() }
    }

    @discardableResult
    func restorePeopleSectionIfUnmodified(
        previousOrder: [String],
        previousHidden: [String],
        expectedCurrentOrder: [String],
        expectedCurrentHidden: [String],
        notify: Bool = false
    ) throws -> Bool {
        try ensureLoadedForWrite()
        guard snapshot.customOrder[.people] == expectedCurrentOrder,
              snapshot.hidden.people == expectedCurrentHidden else {
            return false
        }
        var next = snapshot
        next.customOrder[.people] = previousOrder
        next.hidden.people = previousHidden
        guard next != snapshot else { return false }
        try persist(next)
        snapshot = next
        if notify { onChange?() }
        return true
    }

    /// Removes a deleted item key from a section's custom order.
    func removeCustomItem(_ key: String, in section: SidebarSection, notify: Bool = true) {
        do {
            try removeCustomItemsOrThrow([key], in: section, notify: notify)
        } catch {
            NSLog("Resonant: could not prune deleted item from sidebar order: \(error.localizedDescription)")
        }
    }

    /// Removes deleted item keys from a section's custom order (and hidden companies), persisting before publishing.
    func removeCustomItemsOrThrow(
        _ keys: [String],
        in section: SidebarSection,
        matchBareCompanyKeys: Bool = true,
        notify: Bool = true
    ) throws {
        let targets = Set(keys.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty })
        guard !targets.isEmpty else { return }
        try ensureLoadedForWrite()
        let targetsLower = Set(targets.map { $0.lowercased() })
        var next = snapshot
        if section == .companies {
            let targetsBare = matchBareCompanyKeys ? Set(targets.map { Self.bareCompanyKey($0) }) : []
            let matches: (String) -> Bool = { item in
                let lower = item.lowercased()
                if targetsLower.contains(lower) { return true }
                return matchBareCompanyKeys && targetsBare.contains(Self.bareCompanyKey(item))
            }
            next.customOrder[.companies] = next.customOrder[.companies].filter { !matches($0) }
            next.hidden.companies = next.hidden.companies.filter { !matches($0) }
        } else {
            next.customOrder[section] = next.customOrder[section].filter { !targetsLower.contains($0.lowercased()) }
            if section == .people {
                next.hidden.people = next.hidden.people.filter { !targetsLower.contains($0.lowercased()) }
            }
        }
        guard next != snapshot else { return }
        try persist(next)
        snapshot = next
        if notify { onChange?() }
    }

    /// Replaces any matching custom-order keys with `newKey` while preserving rank.
    func replaceCustomItem(from oldKeys: [String], to newKey: String, in section: SidebarSection, notify: Bool = true) {
        do {
            try replaceCustomItemOrThrow(from: oldKeys, to: newKey, in: section, notify: notify)
        } catch {
            NSLog("Resonant: could not migrate item in sidebar order: \(error.localizedDescription)")
        }
    }

    /// Replaces any matching custom-order keys with `newKey` while preserving rank, persisting before publishing.
    func replaceCustomItemOrThrow(from oldKeys: [String], to newKey: String, in section: SidebarSection, notify: Bool = true) throws {
        let replacement = newKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !replacement.isEmpty else { return }
        let targets = Set(
            oldKeys
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
                .filter { !$0.isEmpty }
        )
        guard !targets.isEmpty else { return }
        try ensureLoadedForWrite()

        func rewrite(_ list: [String]) -> [String] {
            var seen = Set<String>()
            var out: [String] = []
            for raw in list {
                let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { continue }
                let candidate = targets.contains(trimmed.lowercased()) ? replacement : trimmed
                if seen.insert(candidate.lowercased()).inserted {
                    out.append(candidate)
                }
            }
            return out
        }

        var next = snapshot
        next.customOrder[section] = rewrite(next.customOrder[section])
        if section == .companies {
            next.hidden.companies = rewrite(next.hidden.companies)
        } else if section == .people {
            next.hidden.people = rewrite(next.hidden.people)
        }
        guard next != snapshot else { return }
        try persist(next)
        snapshot = next
        if notify { onChange?() }
    }

    private func persist(_ candidate: SidebarOrderSnapshot) throws {
        guard let fileURL else { return }
        guard !loadFailed else { throw OrganizationError.saveFailed }
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try encoder.encode(candidate).write(to: fileURL, options: [.atomic])
        } catch {
            NSLog("Resonant: could not save sidebar order: \(error.localizedDescription)")
            throw OrganizationError.saveFailed
        }
    }

    /// A drag only sends the rows you can see. Hidden items keep their old
    /// slots, so showing one again puts it back where it was.
    /// Mirrors `keepHidden` in WebUI/src/sidebarOrder.ts.
    nonisolated static func keepingHidden(
        _ order: [String],
        previous: [String],
        hidden: Set<String>,
        companyKeys: Bool = false,
        canonicalKey: ((String) -> String)? = nil
    ) -> [String] {
        guard !hidden.isEmpty else { return order }
        func normalize(_ key: String) -> String {
            let trimmed = key.trimmingCharacters(in: .whitespacesAndNewlines)
            if let canonicalKey {
                return canonicalKey(trimmed).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            }
            let lower = trimmed.lowercased()
            return companyKeys ? bareCompanyKey(lower) : lower
        }
        let hiddenNorm = Set(hidden.map(normalize).filter { !$0.isEmpty })
        var presentNorm = Set(order.map(normalize).filter { !$0.isEmpty })
        var result = order
        for (index, key) in previous.enumerated() {
            let nk = normalize(key)
            guard !nk.isEmpty, hiddenNorm.contains(nk), presentNorm.insert(nk).inserted else { continue }
            result.insert(key, at: min(index, result.count))
        }
        return result
    }

    private static func deduplicated(_ ids: [String]) -> [String] {
        var seen = Set<String>()
        var result: [String] = []
        for raw in ids {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { continue }
            result.append(trimmed)
        }
        return result
    }
}
