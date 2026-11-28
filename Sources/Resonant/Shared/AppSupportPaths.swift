import Foundation

enum AppSupportPaths {
    static func resonantRoot(fileManager: FileManager = .default) -> URL {
        let root: URL
        if let supportDirectory = fileManager
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first {
            root = supportDirectory.appendingPathComponent("Resonant", isDirectory: true)
        } else {
            root = fileManager.temporaryDirectory.appendingPathComponent("Resonant", isDirectory: true)
        }

        try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}
