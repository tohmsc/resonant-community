import FluidAudio
import Foundation
import os

/// Excludes re-downloadable on-device ML model directories from Time Machine
/// and other system backups (`URLResourceValues.isExcludedFromBackup`).
///
/// Models live under `~/Library/Application Support/FluidAudio/Models` (which
/// Time Machine backs up by default), so marking the directory excluded keeps
/// multi-gigabyte CoreML weights out of user backups and local snapshots.
enum ModelCacheBackupExclusion {

    private static let log = Logger.resonant("ModelCacheBackupExclusion")

    /// Creates `url` if needed and sets `isExcludedFromBackup = true`.
    @discardableResult
    static func excludeDirectory(_ url: URL, fileManager: FileManager = .default) -> Bool {
        var directoryURL = url
        do {
            if !fileManager.fileExists(atPath: directoryURL.path) {
                try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
            }
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try directoryURL.setResourceValues(values)
            return true
        } catch {
            log.warning(
                "Could not exclude model directory from backup directory=\(directoryURL.lastPathComponent, privacy: .public): \(error.localizedDescription, privacy: .public)"
            )
            return false
        }
    }

    /// Retroactively marks an already-existing model cache directory as excluded
    /// from backups without creating empty directories on machines that haven't
    /// downloaded models yet.
    @discardableResult
    static func excludeIfPresent(_ url: URL, fileManager: FileManager = .default) -> Bool {
        guard fileManager.fileExists(atPath: url.path) else { return false }
        return excludeDirectory(url, fileManager: fileManager)
    }

    /// Excludes existing shared model download directories on launch so
    /// upgrades retroactively stop backing up previously downloaded weights.
    static func excludeExistingDefaultModelDirectories(fileManager: FileManager = .default) {
        _ = excludeIfPresent(MLModelConfigurationUtils.defaultModelsDirectory(), fileManager: fileManager)
    }
}
