import AppKit
import CryptoKit
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

@MainActor
@Observable
final class ProfileAvatarManager {

    enum AvatarSource: Equatable {
        case custom
        case provider
        case initials
    }

    enum AvatarUploadError: LocalizedError, Equatable {
        case fileTooLarge(maxBytes: Int)
        case unreadableImage
        case imageTooSmall(minimumPixels: Int)
        case encodingFailed
        case saveFailed(String)

        var errorDescription: String? {
            switch self {
            case .fileTooLarge(let maxBytes):
                let megabytes = max(1, maxBytes / (1024 * 1024))
                return "Image must be \(megabytes) MB or smaller."
            case .unreadableImage:
                return "Could not read that image. Try a PNG, JPG, or HEIC file."
            case .imageTooSmall(let minimumPixels):
                return "Image must be at least \(minimumPixels) × \(minimumPixels) px. Recommended: \(ProfileAvatarManager.recommendedPixelSize) × \(ProfileAvatarManager.recommendedPixelSize) px."
            case .encodingFailed:
                return "Could not process that image. Try another file."
            case .saveFailed(let reason):
                return "Could not save profile photo: \(reason)"
            }
        }
    }

    nonisolated static let recommendedPixelSize = 256
    nonisolated static let minimumUploadPixelSize = 64
    nonisolated static let minimumRemotePixelSize = 16
    nonisolated static let maxUploadBytes = 5 * 1024 * 1024
    nonisolated static let maxRemoteDownloadBytes = 5 * 1024 * 1024

    nonisolated static let sizeGuidanceText =
        "Recommended: \(recommendedPixelSize) × \(recommendedPixelSize) px (square PNG, JPG, or HEIC, up to 5 MB)."

    nonisolated static let supportedFileTypes: [UTType] = [
        .png,
        .jpeg,
        .heic,
        .tiff,
        .gif,
        .webP,
    ]

    var currentImage: NSImage?
    var source: AvatarSource = .initials
    var isLoadingRemote = false
    var uploadError: String?

    var hasCustomPhoto: Bool { source == .custom }

    private let storageDirectory: URL
    private let fileManager: FileManager
    private let remoteFetcher: @Sendable (URL) async throws -> Data
    private var activeUserId: String?
    private var activeRemoteURLString: String?
    private var remoteLoadTask: Task<Void, Never>?

    init(
        storageDirectory: URL? = nil,
        fileManager: FileManager = .default,
        remoteFetcher: (@Sendable (URL) async throws -> Data)? = nil
    ) {
        self.fileManager = fileManager
        self.storageDirectory = storageDirectory
            ?? AppSupportPaths.resonantRoot(fileManager: fileManager)
                .appendingPathComponent("avatars", isDirectory: true)
        self.remoteFetcher = remoteFetcher ?? { url in
            var request = URLRequest(
                url: url,
                cachePolicy: .reloadIgnoringLocalCacheData,
                timeoutInterval: 15
            )
            request.setValue("image/*", forHTTPHeaderField: "Accept")
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200...299).contains(http.statusCode) else {
                throw AvatarUploadError.unreadableImage
            }
            guard data.count <= ProfileAvatarManager.maxRemoteDownloadBytes else {
                throw AvatarUploadError.fileTooLarge(maxBytes: ProfileAvatarManager.maxRemoteDownloadBytes)
            }
            return data
        }
    }

    // MARK: - Sync & Lifecycle

    func sync(userId: String?, remoteURLString: String?) {
        let normalizedUserId = userId?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        let normalizedRemoteURL = remoteURLString?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty

        remoteLoadTask?.cancel()
        remoteLoadTask = nil
        isLoadingRemote = false

        if activeUserId != normalizedUserId {
            uploadError = nil
        }

        activeUserId = normalizedUserId
        activeRemoteURLString = normalizedRemoteURL

        guard let normalizedUserId else {
            currentImage = nil
            source = .initials
            uploadError = nil
            return
        }

        let customURL = customPhotoURL(for: normalizedUserId)
        if let customImage = loadImage(at: customURL) {
            currentImage = customImage
            source = .custom
            return
        }

        guard let remoteURL = Self.allowedRemoteURL(from: normalizedRemoteURL) else {
            currentImage = nil
            source = .initials
            return
        }

        let cachedURL = cachedRemotePhotoURL(for: normalizedUserId, remoteURL: remoteURL)
        if let cachedImage = loadImage(at: cachedURL) {
            currentImage = cachedImage
            source = .provider
            return
        }

        currentImage = nil
        source = .initials
        isLoadingRemote = true

        let fetcher = remoteFetcher
        let directory = storageDirectory
        let accountKey = Self.sanitizedAccountKey(for: normalizedUserId)

        remoteLoadTask = Task { @MainActor [weak self] in
            defer {
                if let self,
                   self.activeUserId == normalizedUserId,
                   self.activeRemoteURLString == normalizedRemoteURL {
                    self.isLoadingRemote = false
                }
            }

            do {
                let rawData = try await fetcher(remoteURL)
                try Task.checkCancellation()

                let normalizedData = try await Task.detached(priority: .utility) {
                    try Self.normalizeImageData(
                        rawData,
                        targetPixelSize: Self.recommendedPixelSize,
                        minimumPixelSize: Self.minimumRemotePixelSize,
                        maxBytes: Self.maxRemoteDownloadBytes
                    )
                }.value
                try Task.checkCancellation()

                guard let self,
                      self.activeUserId == normalizedUserId,
                      self.activeRemoteURLString == normalizedRemoteURL,
                      !self.fileManager.fileExists(atPath: customURL.path) else {
                    return
                }

                await Task.detached(priority: .utility) {
                    Self.writeRemoteCache(
                        data: normalizedData,
                        destinationURL: cachedURL,
                        directory: directory,
                        accountKey: accountKey
                    )
                }.value

                guard self.activeUserId == normalizedUserId,
                      self.activeRemoteURLString == normalizedRemoteURL,
                      !self.fileManager.fileExists(atPath: customURL.path),
                      let image = NSImage(data: normalizedData) else {
                    return
                }

                self.currentImage = image
                self.source = .provider
            } catch is CancellationError {
                return
            } catch {
                NSLog("ProfileAvatarManager remote fetch failed: %@", error.localizedDescription)
            }
        }
    }

    // MARK: - Custom Upload & Removal

    @discardableResult
    func uploadCustomPhoto(from fileURL: URL, userId: String) -> Bool {
        uploadError = nil
        guard let normalizedUserId = userId.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
            uploadError = "Sign in before uploading a profile photo."
            return false
        }

        do {
            let values = try? fileURL.resourceValues(forKeys: [.fileSizeKey])
            if let fileSize = values?.fileSize, fileSize > Self.maxUploadBytes {
                throw AvatarUploadError.fileTooLarge(maxBytes: Self.maxUploadBytes)
            }

            let rawData: Data
            do {
                rawData = try Data(contentsOf: fileURL, options: .mappedIfSafe)
            } catch {
                throw AvatarUploadError.unreadableImage
            }

            let normalizedData = try Self.normalizeImageData(
                rawData,
                targetPixelSize: Self.recommendedPixelSize,
                minimumPixelSize: Self.minimumUploadPixelSize,
                maxBytes: Self.maxUploadBytes
            )

            try fileManager.createDirectory(at: storageDirectory, withIntermediateDirectories: true)
            let destination = customPhotoURL(for: normalizedUserId)
            do {
                try normalizedData.write(to: destination, options: .atomic)
            } catch {
                throw AvatarUploadError.saveFailed(error.localizedDescription)
            }

            guard let image = NSImage(data: normalizedData) else {
                throw AvatarUploadError.encodingFailed
            }

            remoteLoadTask?.cancel()
            remoteLoadTask = nil
            isLoadingRemote = false
            activeUserId = normalizedUserId
            currentImage = image
            source = .custom
            return true
        } catch {
            uploadError = error.localizedDescription
            return false
        }
    }

    func removeCustomPhoto(userId: String, fallbackRemoteURLString: String?) {
        uploadError = nil
        guard let normalizedUserId = userId.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
            sync(userId: nil, remoteURLString: nil)
            return
        }

        let destination = customPhotoURL(for: normalizedUserId)
        if fileManager.fileExists(atPath: destination.path) {
            try? fileManager.removeItem(at: destination)
        }

        sync(userId: normalizedUserId, remoteURLString: fallbackRemoteURLString)
    }

    // MARK: - Pure Helpers

    nonisolated static func sanitizedAccountKey(for userId: String) -> String {
        let trimmed = userId.trimmingCharacters(in: .whitespacesAndNewlines)
        let digest = SHA256.hash(data: Data(trimmed.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated static func allowedRemoteURL(from rawString: String?) -> URL? {
        guard let trimmed = rawString?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
              let components = URLComponents(string: trimmed),
              components.scheme?.lowercased() == "https",
              let host = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !host.isEmpty,
              components.user == nil,
              components.password == nil else {
            return nil
        }
        return components.url
    }

    nonisolated static func providerLabel(for remoteURLString: String?) -> String {
        guard let host = allowedRemoteURL(from: remoteURLString)?.host?.lowercased() else {
            return "Account photo"
        }
        if host == "googleusercontent.com"
            || host.hasSuffix(".googleusercontent.com")
            || host == "ggpht.com"
            || host.hasSuffix(".ggpht.com") {
            return "Google account photo"
        }
        if host == "githubusercontent.com"
            || host.hasSuffix(".githubusercontent.com") {
            return "GitHub account photo"
        }
        return "Account photo"
    }

    nonisolated static func initials(displayName: String?, email: String?) -> String {
        if let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            let parts = name.split(whereSeparator: \.isWhitespace)
            if parts.count >= 2,
               let first = parts.first?.first,
               let last = parts.last?.first {
                return "\(first)\(last)".uppercased()
            }
            if let first = parts.first?.first {
                return String(first).uppercased()
            }
        }

        if let email = email?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            let localPart = email.split(separator: "@", maxSplits: 1).first.map(String.init) ?? email
            if let first = localPart.first(where: { $0.isLetter || $0.isNumber }) {
                return String(first).uppercased()
            }
        }

        return ""
    }

    nonisolated static func displayLabel(displayName: String?, email: String?) -> String {
        if let name = displayName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            return name
        }
        if let email = email?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty {
            if let localPart = email.split(separator: "@", maxSplits: 1).first, !localPart.isEmpty {
                return String(localPart)
            }
            return email
        }
        return "Account"
    }

    /// Validates, EXIF-orients, center-crops to a 1:1 square, resizes to
    /// `targetPixelSize × targetPixelSize`, and encodes as PNG.
    nonisolated static func normalizeImageData(
        _ data: Data,
        targetPixelSize: Int = recommendedPixelSize,
        minimumPixelSize: Int = minimumUploadPixelSize,
        maxBytes: Int = maxUploadBytes
    ) throws -> Data {
        guard !data.isEmpty else {
            throw AvatarUploadError.unreadableImage
        }
        guard data.count <= maxBytes else {
            throw AvatarUploadError.fileTooLarge(maxBytes: maxBytes)
        }

        guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil) else {
            throw AvatarUploadError.unreadableImage
        }

        let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any]
        let propWidth = (properties?[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue
        let propHeight = (properties?[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue

        if let propWidth, let propHeight {
            guard propWidth > 0, propHeight > 0 else {
                throw AvatarUploadError.unreadableImage
            }
            if min(propWidth, propHeight) < minimumPixelSize {
                throw AvatarUploadError.imageTooSmall(minimumPixels: minimumPixelSize)
            }
        }

        let thumbnailMaxPixelSize: Int
        if let propWidth, let propHeight, propWidth > 0, propHeight > 0 {
            let minSide = min(propWidth, propHeight)
            let maxSide = max(propWidth, propHeight)
            let scale = min(1.0, Double(targetPixelSize * 2) / Double(minSide))
            let desiredMaxSide = Int(ceil(Double(maxSide) * scale))
            thumbnailMaxPixelSize = max(targetPixelSize, min(desiredMaxSide, 4096))
        } else {
            thumbnailMaxPixelSize = max(targetPixelSize * 2, 1024)
        }

        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: thumbnailMaxPixelSize,
        ]

        guard let orientedImage = CGImageSourceCreateThumbnailAtIndex(
            imageSource,
            0,
            thumbnailOptions as CFDictionary
        ) ?? CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
            throw AvatarUploadError.unreadableImage
        }

        if propWidth == nil || propHeight == nil {
            if min(orientedImage.width, orientedImage.height) < minimumPixelSize {
                throw AvatarUploadError.imageTooSmall(minimumPixels: minimumPixelSize)
            }
        }

        let cropSide = min(orientedImage.width, orientedImage.height)
        guard cropSide > 0 else {
            throw AvatarUploadError.unreadableImage
        }

        let cropOriginX = (orientedImage.width - cropSide) / 2
        let cropOriginY = (orientedImage.height - cropSide) / 2
        let cropRect = CGRect(x: cropOriginX, y: cropOriginY, width: cropSide, height: cropSide)

        guard let cropped = orientedImage.cropping(to: cropRect) else {
            throw AvatarUploadError.unreadableImage
        }

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil,
                  width: targetPixelSize,
                  height: targetPixelSize,
                  bitsPerComponent: 8,
                  bytesPerRow: 0,
                  space: colorSpace,
                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            throw AvatarUploadError.encodingFailed
        }

        context.interpolationQuality = .high
        context.draw(
            cropped,
            in: CGRect(x: 0, y: 0, width: targetPixelSize, height: targetPixelSize)
        )

        guard let rendered = context.makeImage() else {
            throw AvatarUploadError.encodingFailed
        }

        let outputData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            outputData as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw AvatarUploadError.encodingFailed
        }

        CGImageDestinationAddImage(destination, rendered, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw AvatarUploadError.encodingFailed
        }

        return outputData as Data
    }

    // MARK: - Disk Paths

    private func customPhotoURL(for userId: String) -> URL {
        let key = Self.sanitizedAccountKey(for: userId)
        return storageDirectory.appendingPathComponent("custom-\(key).png", isDirectory: false)
    }

    private func cachedRemotePhotoURL(for userId: String, remoteURL: URL) -> URL {
        let accountKey = Self.sanitizedAccountKey(for: userId)
        let urlHash = Self.sanitizedAccountKey(for: remoteURL.absoluteString)
        return storageDirectory.appendingPathComponent("remote-\(accountKey)-\(urlHash).png", isDirectory: false)
    }

    private func loadImage(at url: URL) -> NSImage? {
        guard fileManager.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return NSImage(data: data)
    }

    private nonisolated static func writeRemoteCache(
        data: Data,
        destinationURL: URL,
        directory: URL,
        accountKey: String
    ) {
        let fm = FileManager.default
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true)

        let prefix = "remote-\(accountKey)-"
        if let existing = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
            for item in existing where item.lastPathComponent.hasPrefix(prefix) && item != destinationURL {
                try? fm.removeItem(at: item)
            }
        }

        try? data.write(to: destinationURL, options: .atomic)
    }
}

private extension String {
    var nilIfEmpty: String? {
        isEmpty ? nil : self
    }
}
