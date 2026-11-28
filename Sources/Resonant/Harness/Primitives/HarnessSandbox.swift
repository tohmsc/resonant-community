import Foundation

/// Isolated per-case filesystem & SwiftData sandbox.
/// Guarantees the live app's ~/Library/Application Support/Resonant,
/// ~/.resonant/, and UserDefaults are never read or mutated.
@MainActor
final class HarnessSandbox {
    let rootURL: URL
    let storeURL: URL
    let appSupportURL: URL
    private let fileManager = FileManager.default

    init(name: String) throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("resonant-harness-sandbox", isDirectory: true)
            .appendingPathComponent("\(name)-\(UUID().uuidString.prefix(8))", isDirectory: true)
        try fileManager.createDirectory(at: base, withIntermediateDirectories: true)
        self.rootURL = base
        self.storeURL = base.appendingPathComponent("ResonantSandbox.store")
        self.appSupportURL = base.appendingPathComponent("AppSupport", isDirectory: true)
        try fileManager.createDirectory(at: appSupportURL, withIntermediateDirectories: true)
    }

    func makeDataStore() async throws -> DataStore {
        let store = DataStore(storeURLOverride: storeURL)
        await store.setup()
        guard store.isReady else {
            throw NSError(
                domain: "HarnessSandbox",
                code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey: "Failed to initialize sandbox DataStore: \(store.setupError?.localizedDescription ?? "unknown")"
                ]
            )
        }
        return store
    }

    func makeArchiveWriter() -> ArchiveWriter {
        ArchiveWriter(appSupportRoot: appSupportURL)
    }

    func makeRecoveryStore() -> RecoveryStore {
        RecoveryStore(rootURL: appSupportURL)
    }

    func fileURL(_ relativePath: String) -> URL {
        rootURL.appendingPathComponent(relativePath)
    }

    func verifyContainment(paths: [URL]) -> Bool {
        let rootPath = rootURL.standardizedFileURL.path
        return paths.allSatisfy { url in
            url.standardizedFileURL.path.hasPrefix(rootPath)
        }
    }

    func cleanup() {
        try? fileManager.removeItem(at: rootURL)
    }
}
