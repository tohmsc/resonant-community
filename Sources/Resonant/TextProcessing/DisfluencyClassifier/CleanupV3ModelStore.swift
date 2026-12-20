// Adapted from anomalyco/hex (MIT License)
//
// Copyright (c) 2026 Christopher Langton
//
// Permission is hereby granted, free of charge, to any person obtaining a copy
// of this software and associated documentation files (the "Software"), to deal
// in the Software without restriction, including without limitation the rights
// to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
// copies of the Software, and to permit persons to whom the Software is
// furnished to do so, subject to the following conditions:
//
// The above copyright notice and this permission notice shall be included in all
// copies or substantial portions of the Software.
//
// THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
// IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
// FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
// AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
// LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
// OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE
// SOFTWARE.

import CoreML
import CryptoKit
import FluidAudio
import Foundation
import os

/// Pinned schema-3 CleanupTagger model artifact, atomic folder installer, and content-hashed `.mlmodelc` cache.
enum CleanupV3ModelStore {
    private static let log = Logger.resonant("CleanupV3ModelStore")

    struct Artifact: Equatable, Sendable {
        let tag: String
        let asset: String
        let bytes: Int64
        let sha256: String
        let root: String
        let name: String

        var downloadURLs: [URL] {
            #if DEBUG
            if let override = ProcessInfo.processInfo.environment["RESONANT_CLEANUP_MODEL_URL"],
               let url = URL(string: override), !override.isEmpty {
                return [url]
            }
            #endif
            return [
                URL(string: "https://github.com/anomalyco/hex/releases/download/\(tag)/\(asset)")!,
                URL(string: "https://huggingface.co/spashii/HexCleanupTagger-3-macos/resolve/main/\(asset)")!,
            ]
        }

        func partialURL(in modelsDir: URL) -> URL {
            modelsDir.appendingPathComponent("\(asset).partial", isDirectory: false)
        }
    }

    static let taggerV3MacOS = Artifact(
        tag: "model-cleanup-tagger-3",
        asset: "HexCleanupTagger-3-macos.zip",
        bytes: 30_444_561,
        sha256: "7fe0c6d2d0330ad0ed7ceaf82c518cef4c04b12b28dfd12490a7dca9cdc1f603",
        root: "cleanup-v3",
        name: "HexCleanupTagger-3-macos"
    )

    static let archiveLimits = CleanupV3Archive.Limits(entries: 64, bytes: 64 << 20)
    static let packageName = "CleanupTaggerV3.mlpackage"
    static let precompiledName = "CleanupTaggerV3.mlmodelc"
    static let tokenizerName = "tokenizer.json"
    static let runtimeName = "runtime.json"
    static let pinName = ".pin"

    enum StoreError: Error, Equatable, LocalizedError {
        case notInstalled
        case badStatus(Int)
        case sizeMismatch(got: Int64, expected: Int64)
        case checksumMismatch
        case invalidBundle
        case compileFailed(String)

        var errorDescription: String? {
            switch self {
            case .notInstalled:
                "the cleanup model is not installed"
            case .badStatus(let status):
                "cleanup model download failed with HTTP \(status)"
            case .sizeMismatch(let got, let expected):
                "downloaded \(got) bytes for the cleanup model, expected \(expected)"
            case .checksumMismatch:
                "checksum mismatch for the cleanup model"
            case .invalidBundle:
                "the cleanup model bundle is invalid"
            case .compileFailed(let message):
                "could not compile the cleanup model: \(message)"
            }
        }
    }

    static var usesDefaultDirectory: Bool {
        #if DEBUG
        if let value = ProcessInfo.processInfo.environment["RESONANT_CLEANUP_MODEL_DIR"],
           !value.isEmpty {
            return false
        }
        #endif
        return true
    }

    static var modelsDirectory: URL {
        MLModelConfigurationUtils.defaultModelsDirectory()
    }

    static var defaultDirectory: URL {
        #if DEBUG
        if let override = ProcessInfo.processInfo.environment["RESONANT_CLEANUP_MODEL_DIR"],
           !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        #endif
        return modelsDirectory.appendingPathComponent(taggerV3MacOS.root, isDirectory: true)
    }

    static func prepareModelsDirectory(_ directory: URL = modelsDirectory) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = ModelCacheBackupExclusion.excludeDirectory(directory)
    }

    static func pinMatches(in folder: URL, artifact: Artifact = taggerV3MacOS) -> Bool {
        let pinURL = folder.appendingPathComponent(pinName)
        do {
            let pin = try String(contentsOf: pinURL, encoding: .utf8)
            return pin == artifact.sha256
        } catch {
            return false
        }
    }

    /// Validates an installed schema-3 folder.
    static func isInstalled(
        in folder: URL = defaultDirectory,
        requirePin: Bool = usesDefaultDirectory,
        artifact: Artifact = taggerV3MacOS
    ) -> Bool {
        let fm = FileManager.default
        guard isRegularFile(folder.appendingPathComponent(tokenizerName), fileManager: fm) else {
            return false
        }
        if requirePin && !pinMatches(in: folder, artifact: artifact) {
            return false
        }
        do {
            let runtimeData = try Data(contentsOf: folder.appendingPathComponent(runtimeName))
            _ = try CleanupV3Config.parse(runtimeData)
        } catch {
            return false
        }
        return isDirectory(folder.appendingPathComponent(packageName), fileManager: fm)
            || isDirectory(folder.appendingPathComponent(precompiledName), fileManager: fm)
    }

    /// Recursive content hash across all filenames and file digests inside `CleanupTaggerV3.mlpackage`,
    /// ensuring weight-only updates invalidate stale `.mlmodelc` caches.
    static func compiledModelName(in folder: URL, package: String = packageName) throws -> String {
        let packageURL = folder.appendingPathComponent(package, isDirectory: true)
        var hasher = SHA256()
        try hashDirectoryContents(at: packageURL, into: &hasher)
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        let stem = package.hasSuffix(".mlpackage")
            ? String(package.dropLast(".mlpackage".count))
            : package
        return "\(stem).\(digest.prefix(16)).mlmodelc"
    }

    private static func hashDirectoryContents(at directory: URL, into hasher: inout SHA256) throws {
        let fm = FileManager.default
        let urls = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
        for entry in urls {
            hasher.update(data: Data(entry.lastPathComponent.utf8))
            if isDirectory(entry, fileManager: fm) {
                try hashDirectoryContents(at: entry, into: &hasher)
            } else {
                let fileDigest = try sha256(of: entry)
                hasher.update(data: Data(fileDigest.utf8))
            }
        }
    }

    static func resolveCompiledModelURL(
        in folder: URL,
        compile: (URL, URL) throws -> Void = compilePackage
    ) throws -> URL {
        let fm = FileManager.default
        guard isRegularFile(folder.appendingPathComponent(tokenizerName), fileManager: fm),
              isRegularFile(folder.appendingPathComponent(runtimeName), fileManager: fm) else {
            throw StoreError.notInstalled
        }
        let precompiled = folder.appendingPathComponent(precompiledName, isDirectory: true)
        if isDirectory(precompiled, fileManager: fm) {
            return precompiled
        }
        let package = folder.appendingPathComponent(packageName, isDirectory: true)
        guard isDirectory(package, fileManager: fm) else {
            throw StoreError.notInstalled
        }

        let name: String
        do {
            name = try compiledModelName(in: folder, package: packageName)
        } catch {
            throw StoreError.compileFailed(error.localizedDescription)
        }
        let target = folder.appendingPathComponent(name, isDirectory: true)
        if isDirectory(target, fileManager: fm) {
            return target
        }

        let legacyStaging = folder.appendingPathComponent(".CleanupTaggerV3.compiling", isDirectory: true)
        removeQuietly(legacyStaging, fileManager: fm)

        let staging = folder.appendingPathComponent(".CleanupTaggerV3.compiling.\(UUID().uuidString)", isDirectory: true)
        removeQuietly(staging, fileManager: fm)
        do {
            try compile(package, staging)
            if isDirectory(target, fileManager: fm) {
                removeQuietly(staging, fileManager: fm)
            } else {
                try fm.moveItem(at: staging, to: target)
            }
        } catch {
            removeQuietly(staging, fileManager: fm)
            throw StoreError.compileFailed(error.localizedDescription)
        }

        do {
            let entries = try fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
            for entry in entries {
                let other = entry.lastPathComponent
                if other != name && other.hasPrefix("CleanupTaggerV3.") && other.hasSuffix(".mlmodelc") {
                    removeQuietly(entry, fileManager: fm)
                }
            }
        } catch {}
        return target
    }

    /// Atomic folder installation with SHA-256 + byte verification, safe zip unpacking, and `.pin` receipt.
    static func installFolder(
        artifact: Artifact = taggerV3MacOS,
        modelsDir: URL = modelsDirectory,
        isReady: (URL) -> Bool = { isInstalled(in: $0, requirePin: true) },
        fetchArchive: (URL) async throws -> Void
    ) async throws -> URL {
        let fm = FileManager.default
        try prepareModelsDirectory(modelsDir)
        let target = modelsDir.appendingPathComponent(artifact.root, isDirectory: true)
        if pinMatches(in: target, artifact: artifact) && isReady(target) {
            return target
        }

        let partial = artifact.partialURL(in: modelsDir)
        if let existingSize = fileSize(of: partial), existingSize > artifact.bytes {
            removeQuietly(partial, fileManager: fm)
        }

        try await fetchArchive(partial)

        do {
            try verifyArchive(at: partial, artifact: artifact)
        } catch {
            removeQuietly(partial, fileManager: fm)
            throw error
        }

        let staging = modelsDir.appendingPathComponent(".\(artifact.name).unpacking", isDirectory: true)
        removeQuietly(staging, fileManager: fm)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)

        do {
            try CleanupV3Archive.unpack(
                archive: partial,
                destination: staging,
                root: artifact.root,
                limits: archiveLimits
            )
            let extracted = staging.appendingPathComponent(artifact.root, isDirectory: true)
            try Data(artifact.sha256.utf8).write(to: extracted.appendingPathComponent(pinName), options: .atomic)
            guard isReady(extracted) else {
                throw StoreError.invalidBundle
            }
            if fm.fileExists(atPath: target.path) {
                try fm.removeItem(at: target)
            }
            try fm.moveItem(at: extracted, to: target)
            removeQuietly(staging, fileManager: fm)
            removeQuietly(partial, fileManager: fm)
            return target
        } catch {
            removeQuietly(staging, fileManager: fm)
            removeQuietly(partial, fileManager: fm)
            throw error
        }
    }

    static func fetchArchive(
        artifact: Artifact = taggerV3MacOS,
        to partial: URL,
        session: URLSession = .shared
    ) async throws {
        var lastError: Error = StoreError.badStatus(0)
        let fm = FileManager.default
        for url in artifact.downloadURLs {
            do {
                let (tempURL, response) = try await session.download(from: url)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                guard (200...299).contains(status) else {
                    removeQuietly(tempURL, fileManager: fm)
                    throw StoreError.badStatus(status)
                }
                removeQuietly(partial, fileManager: fm)
                try fm.moveItem(at: tempURL, to: partial)
                return
            } catch {
                lastError = error
                log.warning("CleanupV3 download failed from \(url.host ?? "unknown", privacy: .public): \(error.localizedDescription, privacy: .public)")
            }
        }
        throw lastError
    }

    static func startInstall(
        artifact: Artifact = taggerV3MacOS,
        modelsDir: URL = modelsDirectory,
        mayDownload: @escaping @Sendable () async -> Bool = defaultMayDownload,
        onInstalled: @escaping @Sendable () -> Void
    ) {
        let env = ProcessInfo.processInfo.environment
        guard env["XCTestConfigurationFilePath"] == nil,
              env["RESONANT_DISABLE_CLEANUP_TAGGER_DOWNLOAD"] == nil else {
            return
        }
        guard beginInstallAttempt() else { return }
        Task.detached(priority: .utility) {
            guard await mayDownload() else {
                finishInstallAttempt(succeeded: true)
                return
            }
            do {
                _ = try await installFolder(
                    artifact: artifact,
                    modelsDir: modelsDir
                ) { partial in
                    try await fetchArchive(artifact: artifact, to: partial)
                }
                finishInstallAttempt(succeeded: true)
                onInstalled()
            } catch {
                log.warning("CleanupV3 background install failed: \(error.localizedDescription, privacy: .public)")
                finishInstallAttempt(succeeded: false)
            }
        }
    }

    @Sendable
    static func defaultMayDownload() async -> Bool {
        let env = ProcessInfo.processInfo.environment
        guard env["XCTestConfigurationFilePath"] == nil,
              env["RESONANT_DISABLE_CLEANUP_TAGGER_DOWNLOAD"] == nil else {
            return false
        }
        return !(await NetworkPathProbe.currentPathIsExpensive())
    }

    static func verifyArchive(at archive: URL, artifact: Artifact) throws {
        let got = fileSize(of: archive) ?? 0
        guard got == artifact.bytes else {
            throw StoreError.sizeMismatch(got: got, expected: artifact.bytes)
        }
        guard try sha256(of: archive) == artifact.sha256 else {
            throw StoreError.checksumMismatch
        }
    }

    static func sha256(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { closeQuietly(handle) }
        var hasher = SHA256()
        while try autoreleasepool(invoking: {
            guard let chunk = try handle.read(upToCount: 4 << 20), !chunk.isEmpty else { return false }
            hasher.update(data: chunk)
            return true
        }) {}
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    static func fileSize(of url: URL) -> Int64? {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            return (attributes[.size] as? NSNumber)?.int64Value
        } catch {
            return nil
        }
    }

    private static func compilePackage(from source: URL, to destination: URL) throws {
        let resultLock = OSAllocatedUnfairLock<Result<URL, Error>>(
            initialState: .failure(StoreError.compileFailed("the cleanup model did not compile"))
        )
        let done = DispatchSemaphore(value: 0)
        Task.detached(priority: .utility) {
            do {
                let temporary = try await MLModel.compileModel(at: source)
                resultLock.withLock { $0 = .success(temporary) }
            } catch {
                resultLock.withLock { $0 = .failure(error) }
            }
            done.signal()
        }
        done.wait()
        let temporary = try resultLock.withLock { try $0.get() }
        do {
            try FileManager.default.moveItem(at: temporary, to: destination)
        } catch {
            removeQuietly(temporary, fileManager: FileManager.default)
            throw error
        }
    }

    private static func removeQuietly(_ url: URL, fileManager: FileManager) {
        do {
            try fileManager.removeItem(at: url)
        } catch {}
    }

    private static func closeQuietly(_ handle: FileHandle) {
        do {
            try handle.close()
        } catch {}
    }

    private static func isDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDir) && isDir.boolValue
    }

    private static func isRegularFile(_ url: URL, fileManager: FileManager) -> Bool {
        var isDir: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDir) && !isDir.boolValue
    }

    private struct InstallState: Sendable {
        var installing = false
        var lastFailure: ContinuousClock.Instant?
    }

    private static let installRetryCooldown: Duration = .seconds(60)
    private static let installLock = OSAllocatedUnfairLock<InstallState>(initialState: InstallState())

    private static func beginInstallAttempt() -> Bool {
        installLock.withLock { state in
            guard !state.installing else { return false }
            if let lastFailure = state.lastFailure,
               ContinuousClock.now - lastFailure < installRetryCooldown {
                return false
            }
            state.installing = true
            return true
        }
    }

    private static func finishInstallAttempt(succeeded: Bool) {
        installLock.withLock { state in
            state.installing = false
            state.lastFailure = succeeded ? nil : ContinuousClock.now
        }
    }
}
