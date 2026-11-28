import Foundation
import Observation

/// Lightweight organizational folder for categorizing meeting notes (Granola parity).
struct MeetingFolder: Identifiable, Codable, Sendable, Equatable {
    let id: String
    var name: String
    var iconName: String
    var colorHex: String
    var isBuiltIn: Bool

    static let builtInFolders: [MeetingFolder] = [
        MeetingFolder(
            id: "one_on_ones",
            name: "1:1s",
            iconName: "person.2.fill",
            colorHex: "#5E6AD2",
            isBuiltIn: true
        ),
        MeetingFolder(
            id: "engineering",
            name: "Product & Eng",
            iconName: "hammer.fill",
            colorHex: "#0F9D58",
            isBuiltIn: true
        ),
        MeetingFolder(
            id: "customers",
            name: "Customers",
            iconName: "bubble.left.and.bubble.right.fill",
            colorHex: "#E37400",
            isBuiltIn: true
        ),
        MeetingFolder(
            id: "leadership",
            name: "Team & Strategy",
            iconName: "sparkles",
            colorHex: "#9334E6",
            isBuiltIn: true
        ),
    ]
}

@MainActor
@Observable
final class MeetingFolderStore {
    static let shared = MeetingFolderStore()

    private(set) var folders: [MeetingFolder] = []
    @ObservationIgnored private let storageURL: URL

    init(storageURL: URL? = nil) {
        self.storageURL = storageURL ?? AppSupportPaths.resonantRoot()
            .appendingPathComponent("meeting-folders.json")
        load()
    }

    func folder(for id: String?) -> MeetingFolder? {
        guard let id, !id.isEmpty else { return nil }
        return folders.first { $0.id == id }
    }

    @discardableResult
    func addFolder(
        name: String,
        iconName: String = "folder.fill",
        colorHex: String = "#5E6AD2"
    ) -> MeetingFolder {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedName = trimmed.isEmpty ? "Untitled Folder" : trimmed
        let folder = MeetingFolder(
            id: "custom_\(UUID().uuidString.lowercased())",
            name: resolvedName,
            iconName: iconName,
            colorHex: colorHex,
            isBuiltIn: false
        )
        folders.append(folder)
        persist()
        return folder
    }

    /// Returns the folder with `id`, or one already called `name`, creating
    /// it if neither exists. Used to file imported meetings by source.
    @discardableResult
    func ensureFolder(
        id: String,
        name: String,
        iconName: String = "tray.and.arrow.down.fill",
        colorHex: String = "#6B7280"
    ) -> MeetingFolder {
        if let existing = folder(for: id) { return existing }
        if let named = folders.first(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) { return named }
        let folder = MeetingFolder(id: id, name: name, iconName: iconName, colorHex: colorHex, isBuiltIn: false)
        folders.append(folder)
        persist()
        return folder
    }

    func updateFolder(id: String, name: String, iconName: String? = nil, colorHex: String? = nil) {
        guard let index = folders.firstIndex(where: { $0.id == id }) else { return }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            folders[index].name = trimmed
        }
        if let iconName {
            folders[index].iconName = iconName
        }
        if let colorHex {
            folders[index].colorHex = colorHex
        }
        persist()
    }

    func deleteFolder(id: String) {
        guard let target = folders.first(where: { $0.id == id }), !target.isBuiltIn else { return }
        folders.removeAll { $0.id == id }
        persist()
    }

    func assign(folderID: String?, to entry: MeetingEntry) {
        entry.folderID = folderID
    }

    private func load() {
        if let data = try? Data(contentsOf: storageURL),
           let decoded = try? JSONDecoder().decode([MeetingFolder].self, from: data),
           !decoded.isEmpty {
            // Preserve custom edits to built-in names/icons while guaranteeing all built-ins exist.
            var merged = decoded
            for builtIn in MeetingFolder.builtInFolders where !merged.contains(where: { $0.id == builtIn.id }) {
                merged.append(builtIn)
            }
            folders = merged
            return
        }
        folders = MeetingFolder.builtInFolders
    }

    private func persist() {
        do {
            try FileManager.default.createDirectory(
                at: storageURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            let data = try encoder.encode(folders)
            try data.write(to: storageURL, options: .atomic)
        } catch {
            // Persistence failures shouldn't interrupt active meeting note editing.
        }
    }
}
