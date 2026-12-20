import Foundation

enum AppResources {
    static let appBundleName = "Resonant_Resonant.bundle"

    private final class BundleAnchor {}

    private static var defaultContainingBundleURL: URL {
        Bundle(for: BundleAnchor.self).bundleURL
    }

    static func bundle(named bundleName: String) -> Bundle? {
        guard let bundleURL = resolvedBundleURL(named: bundleName) else {
            return nil
        }

        return Bundle(url: bundleURL) ?? Bundle(path: bundleURL.path)
    }

    static func candidateBundleURLs(
        named bundleName: String,
        mainBundleResourceURL: URL? = Bundle.main.resourceURL,
        mainBundleURL: URL = Bundle.main.bundleURL,
        executableURL: URL? = Bundle.main.executableURL,
        containingBundleURL: URL? = nil
    ) -> [URL] {
        let effectiveContainingBundleURL: URL?
        if let containingBundleURL {
            effectiveContainingBundleURL = containingBundleURL
        } else if mainBundleURL == Bundle.main.bundleURL,
                  mainBundleResourceURL == Bundle.main.resourceURL,
                  executableURL == Bundle.main.executableURL {
            effectiveContainingBundleURL = defaultContainingBundleURL
        } else {
            effectiveContainingBundleURL = nil
        }

        let testContainingBundleURL = effectiveContainingBundleURL.flatMap {
            $0.pathExtension == "xctest" ? $0 : nil
        }

        let rawCandidates: [URL?] = [
            mainBundleResourceURL?.appendingPathComponent(bundleName, isDirectory: true),
            mainBundleURL.appendingPathComponent("Contents/Resources/\(bundleName)", isDirectory: true),
            executableURL?.deletingLastPathComponent().appendingPathComponent(bundleName, isDirectory: true),
            executableURL?.resolvingSymlinksInPath().deletingLastPathComponent().appendingPathComponent(bundleName, isDirectory: true),
            mainBundleURL.appendingPathComponent(bundleName, isDirectory: true),
            testContainingBundleURL?.appendingPathComponent("Contents/Resources/\(bundleName)", isDirectory: true),
            testContainingBundleURL?.appendingPathComponent(bundleName, isDirectory: true),
            testContainingBundleURL?.deletingLastPathComponent().appendingPathComponent(bundleName, isDirectory: true),
        ]

        var seenPaths = Set<String>()
        var deduplicated: [URL] = []
        for candidate in rawCandidates.compactMap({ $0 }) {
            let key = candidate.standardizedFileURL.path
            if seenPaths.insert(key).inserted {
                deduplicated.append(candidate)
            }
        }
        return deduplicated
    }

    static func resolvedBundleURL(
        named bundleName: String,
        mainBundleResourceURL: URL? = Bundle.main.resourceURL,
        mainBundleURL: URL = Bundle.main.bundleURL,
        executableURL: URL? = Bundle.main.executableURL,
        containingBundleURL: URL? = nil
    ) -> URL? {
        candidateBundleURLs(
            named: bundleName,
            mainBundleResourceURL: mainBundleResourceURL,
            mainBundleURL: mainBundleURL,
            executableURL: executableURL,
            containingBundleURL: containingBundleURL
        ).first(where: { FileManager.default.fileExists(atPath: $0.path) })
    }

    /// Resolves a resource inside a resource bundle, checking every candidate
    /// bundle location and falling back from `Bundle.url(forResource:)` to
    /// direct filesystem checks (both shallow SwiftPM and deep Xcode layouts).
    static func resourceURL(
        forResource name: String,
        withExtension ext: String,
        subdirectory: String? = nil,
        inBundleNamed bundleName: String = appBundleName,
        mainBundleResourceURL: URL? = Bundle.main.resourceURL,
        mainBundleURL: URL = Bundle.main.bundleURL,
        executableURL: URL? = Bundle.main.executableURL,
        containingBundleURL: URL? = nil
    ) -> URL? {
        let fileManager = FileManager.default
        let fileName = ext.isEmpty ? name : "\(name).\(ext)"
        let relativePath = if let subdirectory, !subdirectory.isEmpty {
            "\(subdirectory)/\(fileName)"
        } else {
            fileName
        }

        let candidates = candidateBundleURLs(
            named: bundleName,
            mainBundleResourceURL: mainBundleResourceURL,
            mainBundleURL: mainBundleURL,
            executableURL: executableURL,
            containingBundleURL: containingBundleURL
        )

        for candidate in candidates where fileManager.fileExists(atPath: candidate.path) {
            if let bundle = Bundle(url: candidate) ?? Bundle(path: candidate.path),
               let url = bundle.url(forResource: name, withExtension: ext, subdirectory: subdirectory),
               isReadableNonEmptyFile(at: url, fileManager: fileManager) {
                return url
            }

            let layoutCandidates = [
                candidate.appendingPathComponent(relativePath, isDirectory: false),
                candidate.appendingPathComponent("Contents/Resources/\(relativePath)", isDirectory: false),
            ]
            if let directURL = layoutCandidates.first(where: { isReadableNonEmptyFile(at: $0, fileManager: fileManager) }) {
                return directURL
            }
        }

        return nil
    }

    private static func isReadableNonEmptyFile(at url: URL, fileManager: FileManager) -> Bool {
        guard fileManager.isReadableFile(atPath: url.path) else {
            return false
        }
        let resolvedURL = url.resolvingSymlinksInPath()
        guard let values = try? resolvedURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              values.isRegularFile == true,
              (values.fileSize ?? 0) > 0 else {
            return false
        }
        return true
    }
}
