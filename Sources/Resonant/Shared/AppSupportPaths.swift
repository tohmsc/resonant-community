import Foundation

enum AppSupportPaths {
    static func directoryName(
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> String {
        AppEnvironment.isCommunityDistribution(infoDictionary: infoDictionary)
            ? "Resonant Community"
            : "Resonant"
    }

    static func resonantRoot(
        fileManager: FileManager = .default,
        infoDictionary: [String: Any]? = Bundle.main.infoDictionary
    ) -> URL {
        let folderName = directoryName(infoDictionary: infoDictionary)
        let root: URL
        if let supportDirectory = fileManager
            .urls(for: .applicationSupportDirectory, in: .userDomainMask)
            .first {
            root = supportDirectory.appendingPathComponent(folderName, isDirectory: true)
        } else {
            root = fileManager.temporaryDirectory.appendingPathComponent(folderName, isDirectory: true)
        }

        try? fileManager.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}
