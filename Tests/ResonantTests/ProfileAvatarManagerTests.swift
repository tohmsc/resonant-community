import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Resonant

@MainActor
final class ProfileAvatarManagerTests: XCTestCase {

    func testAllowedRemoteURLAcceptsHTTPSAndRejectsUnsafeSchemes() {
        XCTAssertEqual(
            ProfileAvatarManager.allowedRemoteURL(from: "https://lh3.googleusercontent.com/a/ACg8oc=s96-c")?.absoluteString,
            "https://lh3.googleusercontent.com/a/ACg8oc=s96-c"
        )
        XCTAssertEqual(
            ProfileAvatarManager.allowedRemoteURL(from: " https://avatars.githubusercontent.com/u/12345?v=4 ")?.absoluteString,
            "https://avatars.githubusercontent.com/u/12345?v=4"
        )

        XCTAssertNil(ProfileAvatarManager.allowedRemoteURL(from: "http://lh3.googleusercontent.com/a/photo"))
        XCTAssertNil(ProfileAvatarManager.allowedRemoteURL(from: "file:///etc/passwd"))
        XCTAssertNil(ProfileAvatarManager.allowedRemoteURL(from: "https://user:pass@example.com/avatar.png"))
        XCTAssertNil(ProfileAvatarManager.allowedRemoteURL(from: "   "))
        XCTAssertNil(ProfileAvatarManager.allowedRemoteURL(from: nil))
    }

    func testProviderLabelIdentifiesGoogleGitHubAndGenericHosts() {
        XCTAssertEqual(
            ProfileAvatarManager.providerLabel(for: "https://lh3.googleusercontent.com/a/photo=s96-c"),
            "Google account photo"
        )
        XCTAssertEqual(
            ProfileAvatarManager.providerLabel(for: "https://avatars.githubusercontent.com/u/42?v=4"),
            "GitHub account photo"
        )
        XCTAssertEqual(
            ProfileAvatarManager.providerLabel(for: "https://cdn.example.com/avatar.png"),
            "Account photo"
        )
    }

    func testInitialsAndDisplayLabelFallbacks() {
        XCTAssertEqual(ProfileAvatarManager.initials(displayName: "Thomas Smith", email: "thomas@gmail.com"), "TS")
        XCTAssertEqual(ProfileAvatarManager.initials(displayName: "Thomas", email: "thomas@gmail.com"), "T")
        XCTAssertEqual(ProfileAvatarManager.initials(displayName: nil, email: "alex@gmail.com"), "A")
        XCTAssertEqual(ProfileAvatarManager.initials(displayName: "  ", email: nil), "")

        XCTAssertEqual(ProfileAvatarManager.displayLabel(displayName: "Thomas Smith", email: "thomas@gmail.com"), "Thomas Smith")
        XCTAssertEqual(ProfileAvatarManager.displayLabel(displayName: nil, email: "thomas@gmail.com"), "thomas")
        XCTAssertEqual(ProfileAvatarManager.displayLabel(displayName: nil, email: nil), "Account")
    }

    func testNormalizeImageDataCenterCropsRectangularImageToRecommendedSquare() throws {
        let sourceData = makePNGData(width: 400, height: 200)
        let normalized = try ProfileAvatarManager.normalizeImageData(sourceData)

        let dimensions = decodedPixelSize(of: normalized)
        XCTAssertEqual(dimensions?.width, ProfileAvatarManager.recommendedPixelSize)
        XCTAssertEqual(dimensions?.height, ProfileAvatarManager.recommendedPixelSize)
    }

    func testNormalizeImageDataRejectsUndersizedImage() {
        let tinyData = makePNGData(width: 32, height: 32)
        XCTAssertThrowsError(try ProfileAvatarManager.normalizeImageData(tinyData)) { error in
            XCTAssertEqual(
                error as? ProfileAvatarManager.AvatarUploadError,
                .imageTooSmall(minimumPixels: ProfileAvatarManager.minimumUploadPixelSize)
            )
        }
    }

    func testNormalizeImageDataRejectsOversizedPayload() {
        let oversized = Data(repeating: 0, count: 1024)
        XCTAssertThrowsError(
            try ProfileAvatarManager.normalizeImageData(oversized, maxBytes: 512)
        ) { error in
            XCTAssertEqual(
                error as? ProfileAvatarManager.AvatarUploadError,
                .fileTooLarge(maxBytes: 512)
            )
        }
    }

    func testNormalizeImageDataRejectsCorruptedBytes() {
        let invalid = Data("not-an-image".utf8)
        XCTAssertThrowsError(try ProfileAvatarManager.normalizeImageData(invalid)) { error in
            XCTAssertEqual(
                error as? ProfileAvatarManager.AvatarUploadError,
                .unreadableImage
            )
        }
    }

    func testUploadCustomPhotoPersistsOverridesProviderAndRevertsOnRemoval() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("ProfileAvatarManagerTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let storageDir = tempRoot.appendingPathComponent("avatars", isDirectory: true)
        let remotePNG = makePNGData(width: 96, height: 96, color: (30, 150, 80, 255))
        let remoteURLString = "https://lh3.googleusercontent.com/a/test-avatar=s96-c"

        let manager = ProfileAvatarManager(
            storageDirectory: storageDir,
            remoteFetcher: { _ in remotePNG }
        )

        manager.sync(userId: "user-a", remoteURLString: remoteURLString)
        for _ in 0..<40 where manager.source != .provider {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(manager.source, .provider)
        XCTAssertNotNil(manager.currentImage)

        let uploadFileURL = tempRoot.appendingPathComponent("custom.png")
        try makePNGData(width: 300, height: 180, color: (220, 90, 40, 255)).write(to: uploadFileURL)

        let didUpload = manager.uploadCustomPhoto(from: uploadFileURL, userId: "user-a")
        XCTAssertTrue(didUpload)
        XCTAssertEqual(manager.source, .custom)
        XCTAssertTrue(manager.hasCustomPhoto)
        XCTAssertNil(manager.uploadError)
        XCTAssertNotNil(manager.currentImage)

        // Fresh manager instance loads persisted custom photo immediately without network.
        let persistedManager = ProfileAvatarManager(
            storageDirectory: storageDir,
            remoteFetcher: { _ in
                XCTFail("Should not fetch remote avatar when custom photo exists")
                return Data()
            }
        )
        persistedManager.sync(userId: "user-a", remoteURLString: remoteURLString)
        XCTAssertEqual(persistedManager.source, .custom)
        XCTAssertNotNil(persistedManager.currentImage)

        // Switching accounts does not leak user-a's custom photo to user-b.
        persistedManager.sync(userId: "user-b", remoteURLString: nil)
        XCTAssertEqual(persistedManager.source, .initials)
        XCTAssertNil(persistedManager.currentImage)

        // Removing custom photo for user-a falls back to cached provider photo.
        persistedManager.sync(userId: "user-a", remoteURLString: remoteURLString)
        XCTAssertEqual(persistedManager.source, .custom)
        persistedManager.removeCustomPhoto(userId: "user-a", fallbackRemoteURLString: remoteURLString)
        XCTAssertEqual(persistedManager.source, .provider)
        XCTAssertNotNil(persistedManager.currentImage)

        // Signing out clears in-memory state.
        persistedManager.sync(userId: nil, remoteURLString: nil)
        XCTAssertEqual(persistedManager.source, .initials)
        XCTAssertNil(persistedManager.currentImage)
    }

    // MARK: - Helpers

    private func makePNGData(
        width: Int,
        height: Int,
        color: (UInt8, UInt8, UInt8, UInt8) = (40, 120, 220, 255)
    ) -> Data {
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
        let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        context.setFillColor(
            red: CGFloat(color.0) / 255.0,
            green: CGFloat(color.1) / 255.0,
            blue: CGFloat(color.2) / 255.0,
            alpha: CGFloat(color.3) / 255.0
        )
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let image = context.makeImage()!

        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(
            output as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        )!
        CGImageDestinationAddImage(destination, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private func decodedPixelSize(of data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            return nil
        }
        return (image.width, image.height)
    }
}
