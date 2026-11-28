import Foundation

/// Zoom's local recordings ("Record on this computer"), transcribed on this
/// Mac through the same pipeline as an imported audio file. Zoom saves each
/// one as `~/Documents/Zoom/<yyyy-MM-dd HH.mm.ss Topic>/` with an audio file
/// (`audio<digits>.m4a`, or `audio_only.m4a` on newer clients).
enum ZoomLocalRecordings {
    struct Recording: Equatable, Sendable {
        let key: String
        let topic: String
        let startedAt: Date
        let audioURL: URL
    }

    static var defaultFolder: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Documents/Zoom", isDirectory: true)
    }

    static func scan(folder: URL = defaultFolder) -> [Recording] {
        let fm = FileManager.default
        guard let dirs = try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
        return dirs.compactMap { dir -> Recording? in
            guard (try? dir.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true,
                  let (date, topic) = parseFolderName(dir.lastPathComponent),
                  let files = try? fm.contentsOfDirectory(atPath: dir.path)
            else { return nil }
            let audio = files.filter { $0.lowercased().hasSuffix(".m4a") }
                .sorted { a, b in (a == "audio_only.m4a" ? 0 : 1, a) < (b == "audio_only.m4a" ? 0 : 1, b) }
                .first
            guard let audio else { return nil }
            return Recording(key: "zoom-local:\(dir.lastPathComponent)", topic: topic, startedAt: date, audioURL: dir.appendingPathComponent(audio))
        }
        .sorted { $0.startedAt < $1.startedAt }
    }

    /// "2023-04-14 17.27.26 Knowd Daily Huddle" → (date, "Knowd Daily Huddle").
    static func parseFolderName(_ name: String) -> (Date, String)? {
        let parts = name.split(separator: " ", maxSplits: 2).map(String.init)
        guard parts.count >= 2 else { return nil }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH.mm.ss"
        guard let date = f.date(from: "\(parts[0]) \(parts[1])") else { return nil }
        let topic = parts.count == 3 ? parts[2].trimmingCharacters(in: .whitespaces) : ""
        return (date, topic.isEmpty ? "Zoom meeting" : topic)
    }
}

/// What's already been imported from sources whose meetings get fresh IDs
/// (audio transcribed here), so running an import again skips them.
struct ImportLedger {
    let url: URL
    init(url: URL = AppSupportPaths.resonantRoot().appendingPathComponent("import-ledger.json")) { self.url = url }

    func keys() -> Set<String> {
        guard let data = try? Data(contentsOf: url), let keys = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        return Set(keys)
    }

    func add(_ key: String) {
        var all = keys()
        all.insert(key)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(all.sorted()).write(to: url, options: .atomic)
    }
}
