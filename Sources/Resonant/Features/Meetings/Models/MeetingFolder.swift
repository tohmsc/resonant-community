import Foundation
import Observation

/// Organizational project for categorizing meeting notes (`meeting-folders.json`).
struct MeetingFolder: Identifiable, Codable, Sendable, Equatable {
    enum EmojiUpdate: Equatable, Sendable {
        case keep
        case set(String?)
    }

    let id: String
    var name: String
    var iconName: String
    var colorHex: String
    var emoji: String?
    var isBuiltIn: Bool
    var origin: String

    init(
        id: String,
        name: String,
        iconName: String = "folder.fill",
        colorHex: String = "#5E6AD2",
        emoji: String? = nil,
        isBuiltIn: Bool = false,
        origin: String? = nil
    ) {
        self.id = id
        self.name = name
        self.iconName = iconName
        self.colorHex = colorHex
        self.emoji = Self.normalizedEmoji(emoji)
        self.isBuiltIn = isBuiltIn
        self.origin = origin ?? (isBuiltIn ? "template" : "user")
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, iconName, colorHex, emoji, isBuiltIn, origin
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        iconName = try c.decodeIfPresent(String.self, forKey: .iconName) ?? "folder.fill"
        colorHex = try c.decodeIfPresent(String.self, forKey: .colorHex) ?? "#5E6AD2"
        emoji = Self.normalizedEmoji(try c.decodeIfPresent(String.self, forKey: .emoji))
        let legacyBuiltIn = try c.decodeIfPresent(Bool.self, forKey: .isBuiltIn) ?? false
        isBuiltIn = legacyBuiltIn
        origin = try c.decodeIfPresent(String.self, forKey: .origin) ?? (legacyBuiltIn ? "template" : "user")
    }

    /// Normalizes a user-supplied custom folder emoji to a single valid emoji
    /// grapheme cluster, rejecting plain text, whitespace, lone variation
    /// selectors/regional indicators, and oversized strings.
    static func normalizedEmoji(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let firstChar = trimmed.first else { return nil }
        let cluster = String(firstChar)
        guard cluster.utf8.count <= 40 else { return nil }
        let scalars = Array(cluster.unicodeScalars)
        guard let firstScalar = scalars.first else { return nil }
        let isRegionalIndicator: (UnicodeScalar) -> Bool = {
            (0x1F1E6...0x1F1FF).contains($0.value)
        }
        if scalars.contains(where: { $0.value == 0x20E3 }) {
            let isKeycapBase = firstScalar == "#" || firstScalar == "*" || ("0"..."9").contains(firstScalar)
            let isValidKeycapSequence = (scalars.count == 2 && scalars[1].value == 0x20E3)
                || (scalars.count == 3 && scalars[1].value == 0xFE0F && scalars[2].value == 0x20E3)
            return (isKeycapBase && isValidKeycapSequence) ? cluster : nil
        }
        if scalars.allSatisfy(isRegionalIndicator) {
            return scalars.count == 2 ? cluster : nil
        }
        let isSkinToneModifier = (0x1F3FB...0x1F3FF).contains(firstScalar.value)
        let isLeadingPictographic = !firstScalar.isASCII
            && firstScalar.properties.isEmoji
            && !isRegionalIndicator(firstScalar)
            && !isSkinToneModifier
        return isLeadingPictographic ? cluster : nil
    }

    struct ProjectTemplate: Identifiable, Codable, Sendable, Equatable {
        let id: String
        let name: String
        let hint: String
        let iconName: String
        let colorHex: String
        let suggestedKeywords: [String]
    }

    static let legacyBuiltInIDs: Set<String> = [
        "one_on_ones",
        "engineering",
        "customers",
        "leadership",
    ]

    static let legacyDefaultNames: [String: String] = [
        "one_on_ones": "1:1s",
        "engineering": "Product & Eng",
        "customers": "Customers",
        "leadership": "Team & Strategy",
    ]

    /// Legacy default folders that `origin/main` supplied in memory even when
    /// `meeting-folders.json` did not exist yet; recreated as deletable template
    /// projects when referenced by existing `MeetingEntry.folderID` values.
    static let legacyBuiltInFolders: [MeetingFolder] = [
        MeetingFolder(
            id: "one_on_ones",
            name: "1:1s",
            iconName: "person.2.fill",
            colorHex: "#5E6AD2",
            isBuiltIn: false,
            origin: "template:one_on_ones"
        ),
        MeetingFolder(
            id: "engineering",
            name: "Product & Eng",
            iconName: "hammer.fill",
            colorHex: "#0F9D58",
            isBuiltIn: false,
            origin: "template:engineering"
        ),
        MeetingFolder(
            id: "customers",
            name: "Customers",
            iconName: "bubble.left.and.bubble.right.fill",
            colorHex: "#E37400",
            isBuiltIn: false,
            origin: "template:customers"
        ),
        MeetingFolder(
            id: "leadership",
            name: "Team & Strategy",
            iconName: "flag.fill",
            colorHex: "#9334E6",
            isBuiltIn: false,
            origin: "template:leadership"
        ),
    ]

    static let projectTemplates: [ProjectTemplate] = [
        ProjectTemplate(
            id: "sales_calls",
            name: "Sales Calls",
            hint: "Calls with prospects and new companies",
            iconName: "briefcase.fill",
            colorHex: "#5E6AD2",
            suggestedKeywords: ["demo", "pricing", "pilot", "proposal", "sales", "discovery"]
        ),
        ProjectTemplate(
            id: "customers",
            name: "Existing Customers",
            hint: "Onboarding, check-ins and renewals",
            iconName: "bubble.left.and.bubble.right.fill",
            colorHex: "#E37400",
            suggestedKeywords: ["onboarding", "renewal", "qbr", "support", "customer"]
        ),
        ProjectTemplate(
            id: "hiring",
            name: "Hiring",
            hint: "Candidate screens and debriefs",
            iconName: "person.badge.shield.checkmark.fill",
            colorHex: "#0F9D58",
            suggestedKeywords: ["interview", "candidate", "debrief", "screen", "hiring"]
        ),
        ProjectTemplate(
            id: "one_on_ones",
            name: "1:1s",
            hint: "Regular 1:1 check-ins",
            iconName: "person.2.fill",
            colorHex: "#5E6AD2",
            suggestedKeywords: ["1:1", "1-1", "one on one", "check-in"]
        ),
        ProjectTemplate(
            id: "engineering",
            name: "Product & Eng",
            hint: "Design reviews, architecture and sprints",
            iconName: "hammer.fill",
            colorHex: "#0F9D58",
            suggestedKeywords: ["standup", "sprint", "architecture", "design review", "retro"]
        ),
        ProjectTemplate(
            id: "leadership",
            name: "Team & Strategy",
            hint: "Planning, OKRs and leadership syncs",
            iconName: "flag.fill",
            colorHex: "#9334E6",
            suggestedKeywords: ["roadmap", "strategy", "okr", "all hands", "leadership"]
        ),
    ]

    static let builtInFolders: [MeetingFolder] = []
}

@MainActor
@Observable
final class MeetingFolderStore {
    static let shared = MeetingFolderStore()

    private(set) var folders: [MeetingFolder] = []
    @ObservationIgnored private let storageURL: URL
    @ObservationIgnored private var loadFailed = false

    init(storageURL: URL? = nil) {
        self.storageURL = storageURL ?? AppSupportPaths.resonantRoot()
            .appendingPathComponent("meeting-folders.json")
        load()
    }

    func reloadIfLoadFailed() throws {
        try ensureLoadedForWrite()
    }

    /// Refuses to overwrite an existing unreadable/corrupt folder file with an
    /// empty fallback. If the file has since been repaired or removed, reloads it
    /// before staging any mutation.
    private func ensureLoadedForWrite() throws {
        guard loadFailed else { return }
        switch JSONStoreIO.read([MeetingFolder].self, from: storageURL) {
        case .loaded(let decoded):
            folders = Self.sanitizeLoadedFolders(decoded)
            loadFailed = false
        case .missing:
            folders = []
            loadFailed = false
        case .failed(let error):
            NSLog("Resonant: refusing to overwrite unreadable meeting folders: \(error.localizedDescription)")
            throw OrganizationError.saveFailed
        }
    }

    func folder(for id: String?) -> MeetingFolder? {
        guard let id, !id.isEmpty else { return nil }
        return folders.first { $0.id == id }
    }

    private func makeFolder(
        id: String? = nil,
        name: String,
        origin: String = "user",
        iconName: String = "folder.fill",
        colorHex: String = "#5E6AD2",
        emoji: String? = nil
    ) -> MeetingFolder {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmed.isEmpty ? "Untitled Project" : trimmed
        let resolvedID: String
        if let id, !id.isEmpty, folder(for: id) == nil {
            resolvedID = id
        } else {
            resolvedID = "custom_\(UUID().uuidString.lowercased())"
        }
        return MeetingFolder(
            id: resolvedID,
            name: resolvedName,
            iconName: iconName,
            colorHex: colorHex,
            emoji: emoji,
            isBuiltIn: false,
            origin: origin
        )
    }

    @discardableResult
    func addFolder(
        id: String? = nil,
        name: String,
        origin: String = "user",
        iconName: String = "folder.fill",
        colorHex: String = "#5E6AD2",
        emoji: String? = nil
    ) -> MeetingFolder {
        let canWrite = (try? ensureLoadedForWrite()) != nil
        let folder = makeFolder(id: id, name: name, origin: origin, iconName: iconName, colorHex: colorHex, emoji: emoji)
        guard canWrite else { return folder }
        var next = folders
        next.append(folder)
        if (try? persist(next)) != nil {
            folders = next
        }
        return folder
    }

    /// Stages adding a folder and persists before publishing in-memory state.
    @discardableResult
    func addFolderOrThrow(
        id: String? = nil,
        name: String,
        origin: String = "user",
        iconName: String = "folder.fill",
        colorHex: String = "#5E6AD2",
        emoji: String? = nil
    ) throws -> MeetingFolder {
        try ensureLoadedForWrite()
        let folder = makeFolder(id: id, name: name, origin: origin, iconName: iconName, colorHex: colorHex, emoji: emoji)
        var next = folders
        next.append(folder)
        try persist(next)
        folders = next
        return folder
    }

    /// Returns the folder with `id`, or one already called `name`, creating
    /// and persisting it if neither exists. Used to file imported meetings by source.
    @discardableResult
    func ensureFolder(
        id: String,
        name: String,
        iconName: String = "tray.and.arrow.down.fill",
        colorHex: String = "#6B7280"
    ) throws -> MeetingFolder {
        try ensureLoadedForWrite()
        if let existing = folder(for: id) { return existing }
        if let named = folders.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return named }
        let folder = MeetingFolder(id: id, name: name, iconName: iconName, colorHex: colorHex, isBuiltIn: false, origin: "user")
        var next = folders
        next.append(folder)
        try persist(next)
        folders = next
        return folder
    }

    func updateFolder(
        id: String,
        name: String,
        iconName: String? = nil,
        colorHex: String? = nil,
        emoji: MeetingFolder.EmojiUpdate = .keep
    ) {
        try? updateFolderOrThrow(id: id, name: name, iconName: iconName, colorHex: colorHex, emoji: emoji)
    }

    /// Stages renaming/styling a folder and persists before publishing in-memory state.
    func updateFolderOrThrow(
        id: String,
        name: String,
        iconName: String? = nil,
        colorHex: String? = nil,
        emoji: MeetingFolder.EmojiUpdate = .keep
    ) throws {
        try ensureLoadedForWrite()
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        var next = folders
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            next[index].name = trimmed
        }
        if let iconName {
            next[index].iconName = iconName
        }
        if let colorHex {
            next[index].colorHex = colorHex
        }
        if case .set(let rawEmoji) = emoji {
            next[index].emoji = MeetingFolder.normalizedEmoji(rawEmoji)
        }
        guard next != folders else { return }
        try persist(next)
        folders = next
    }

    func deleteFolder(id: String) {
        try? deleteFolderOrThrow(id: id)
    }

    /// Stages deleting a folder and persists before publishing in-memory state.
    func deleteFolderOrThrow(id: String) throws {
        try ensureLoadedForWrite()
        guard folders.contains(where: { $0.id == id }) else { return }
        var next = folders
        next.removeAll { $0.id == id }
        try persist(next)
        folders = next
    }

    /// Restores a previously snapshotted folder list after a downstream failure.
    func restoreFolders(_ previous: [MeetingFolder]) throws {
        guard previous != folders else { return }
        try persist(previous)
        folders = previous
    }

    private var removedBuiltInsURL: URL {
        storageURL.deletingPathExtension().appendingPathExtension("removed-built-ins.json")
    }

    private static func sanitizeLoadedFolders(_ decoded: [MeetingFolder]) -> [MeetingFolder] {
        var seenIDs: Set<String> = []
        var merged: [MeetingFolder] = []
        for folder in decoded {
            guard seenIDs.insert(folder.id).inserted else { continue }
            merged.append(folder)
        }
        for builtIn in MeetingFolder.builtInFolders where seenIDs.insert(builtIn.id).inserted {
            merged.append(builtIn)
        }
        // Sparkle and star icons are retired app-wide; swap any saved one
        // for the template/built-in's current icon, or a plain folder.
        return merged.map { folder in
            guard Self.isRetiredIcon(folder.iconName) else { return folder }
            var replaced = folder
            replaced.iconName = MeetingFolder.projectTemplates.first(where: { $0.id == folder.id })?.iconName
                ?? MeetingFolder.builtInFolders.first(where: { $0.id == folder.id })?.iconName
                ?? "folder.fill"
            return replaced
        }
    }

    private func loadStoredFoldersForMigrationOrThrow() throws -> [MeetingFolder] {
        switch JSONStoreIO.read([MeetingFolder].self, from: storageURL) {
        case .loaded(let decoded):
            return Self.sanitizeLoadedFolders(decoded)
        case .missing:
            return []
        case .failed(let error):
            NSLog("Resonant: could not read meeting folders for migration: \(error.localizedDescription)")
            throw OrganizationError.saveFailed
        }
    }

    private func loadRemovedLegacyBuiltInIDsOrThrow() throws -> Set<String> {
        switch JSONStoreIO.read([String].self, from: removedBuiltInsURL) {
        case .loaded(let ids):
            return Set(ids)
        case .missing:
            return []
        case .failed(let error):
            NSLog("Resonant: could not read removed built-in markers for migration: \(error.localizedDescription)")
            throw OrganizationError.saveFailed
        }
    }

    /// One-time migration from legacy undeletable built-in folders: drops any
    /// untouched empty legacy built-in folder (keeping used or renamed ones),
    /// reconstructs referenced legacy defaults when upgrading from an absent
    /// folder file (honoring legacy deletion markers), and marks kept ones as
    /// `"template:*"` origin so every project is deletable.
    @discardableResult
    func pruneEmptyLegacyBuiltIns(usedFolderIDs: Set<String>) -> Bool {
        (try? pruneEmptyLegacyBuiltInsOrThrow(usedFolderIDs: usedFolderIDs)) ?? false
    }

    /// Throwing variant of legacy built-in migration that distinguishes missing
    /// files from read/decode failures and propagates errors before publishing.
    @discardableResult
    func pruneEmptyLegacyBuiltInsOrThrow(usedFolderIDs: Set<String>) throws -> Bool {
        let sourceFolders = try loadStoredFoldersForMigrationOrThrow()
        let removedLegacyIDs = try loadRemovedLegacyBuiltInIDsOrThrow()
        var changed = false
        var updated: [MeetingFolder] = []
        for var folder in sourceFolders {
            if folder.isBuiltIn && MeetingFolder.legacyBuiltInIDs.contains(folder.id) {
                changed = true
                if removedLegacyIDs.contains(folder.id) {
                    continue
                }
                let defaultName = MeetingFolder.legacyDefaultNames[folder.id]
                let wasRenamed = defaultName.map {
                    folder.name.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare($0) != .orderedSame
                } ?? false
                if !usedFolderIDs.contains(folder.id) && !wasRenamed {
                    continue
                }
                folder.isBuiltIn = false
                folder.origin = "template:\(folder.id)"
            }
            updated.append(folder)
        }
        let existingIDs = Set(updated.map(\.id))
        for legacy in MeetingFolder.legacyBuiltInFolders {
            guard usedFolderIDs.contains(legacy.id),
                  !existingIDs.contains(legacy.id),
                  !removedLegacyIDs.contains(legacy.id) else { continue }
            updated.append(legacy)
            changed = true
        }
        let wasLoadFailed = loadFailed
        loadFailed = false
        if changed {
            do {
                try persist(updated)
                folders = updated
            } catch {
                loadFailed = wasLoadFailed
                throw error
            }
        } else if updated != folders {
            folders = updated
        }
        return changed
    }

    func assign(folderID: String?, to entry: MeetingEntry) {
        entry.folderID = folderID
    }

    /// SF Symbols the app no longer uses (enforced by scripts/check_repo_invariants.py).
    static func isRetiredIcon(_ name: String) -> Bool {
        name.hasPrefix("sparkle") || name.hasPrefix("star") || name == "wand.and.stars" || name == "wand.and.stars.inverse"
    }

    private func load() {
        switch JSONStoreIO.read([MeetingFolder].self, from: storageURL) {
        case .loaded(let decoded):
            folders = Self.sanitizeLoadedFolders(decoded)
            loadFailed = false
        case .missing:
            folders = []
            loadFailed = false
        case .failed(let error):
            NSLog("Resonant: could not read meeting folders: \(error.localizedDescription)")
            folders = []
            loadFailed = true
        }
    }

    private func persist(_ candidate: [MeetingFolder]) throws {
        guard !loadFailed else { throw OrganizationError.saveFailed }
        do {
            try FileManager.default.createDirectory(
                at: storageURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(candidate)
            try data.write(to: storageURL, options: .atomic)
        } catch {
            NSLog("Resonant: could not save meeting folders: \(error.localizedDescription)")
            throw OrganizationError.saveFailed
        }
    }
}
