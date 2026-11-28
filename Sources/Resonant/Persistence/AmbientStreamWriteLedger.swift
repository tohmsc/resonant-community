import Foundation

/// The modification date that each of this process's own ambient-stream
/// writes left behind.
///
/// Workspace sync re-imports ambient JSONL files that change. The app appends
/// to today's file on every app or window switch, so each switch made sync
/// decode the whole ambient history again (208 MB, 166k events on one Mac) and
/// fetch every stored snapshot: over half a CPU core during active use. Those
/// lines came out of SwiftData in the first place, so sync treats a file whose
/// date still matches the last own write as unchanged.
final class AmbientStreamWriteLedger: @unchecked Sendable {
    static let shared = AmbientStreamWriteLedger()

    private let lock = NSLock()
    private var datesByPath: [String: Date] = [:]

    /// Call right after this process finishes writing `fileURL`.
    func recordWrite(to fileURL: URL) {
        let date = FileModificationDate.read(fileURL)
        let key = Self.key(for: fileURL)
        lock.withLock { datesByPath[key] = date }
    }

    /// Whether `fileURL` still has the date of this process's last write to it.
    func isOwnWrite(_ fileURL: URL, modificationDate: Date) -> Bool {
        let key = Self.key(for: fileURL)
        return lock.withLock { datesByPath[key] == modificationDate }
    }

    private static func key(for url: URL) -> String {
        url.standardizedFileURL.path.lowercased()
    }
}

/// Modification dates for workspace mirror files, read the same way by sync
/// and by the writers it compares against.
enum FileModificationDate {
    /// `FileManager.attributesOfItem` also reads every extended attribute
    /// (listxattr plus getxattr for each file). Across the ~200 mirror files
    /// sync checks every 5 s, that cost about a second of CPU per pass.
    static func read(_ url: URL) -> Date? {
        var url = url
        url.removeAllCachedResourceValues()
        return (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
    }
}
