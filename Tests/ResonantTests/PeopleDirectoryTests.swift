import AppKit
import ImageIO
import UniformTypeIdentifiers
import XCTest
@testable import Resonant

@MainActor
final class PeopleDirectoryTests: XCTestCase {

    func testBuildDeduplicatesPeopleMatchesNamesToEmailsAndExcludesLocalUser() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let earlier = now.addingTimeInterval(-3600)
        let activeMeeting = PeopleDirectoryBuilder.MeetingInput(
            id: UUID(),
            startedAt: now.addingTimeInterval(600),
            durationSeconds: 300,
            organizerName: "Active Speaker",
            attendeeNames: ["Active Speaker"],
            attendeeEmails: ["active@example.com"],
            isActive: true
        )
        let meeting1 = PeopleDirectoryBuilder.MeetingInput(
            id: UUID(),
            startedAt: earlier,
            durationSeconds: 1800,
            organizerName: "Alex Rivera",
            attendeeNames: ["Alex Rivera", "You User", "Sam Patel"],
            attendeeEmails: ["alex.rivera@acme.com", "me@company.com", "sam.patel@acme.com"],
            isActive: false
        )
        let meeting2 = PeopleDirectoryBuilder.MeetingInput(
            id: UUID(),
            startedAt: now,
            durationSeconds: 1200,
            organizerName: nil,
            attendeeNames: ["Alex Rivera"],
            attendeeEmails: ["ALEX.RIVERA@acme.com"],
            isActive: false
        )

        let profiles = PeopleDirectoryBuilder.build(
            from: [activeMeeting, meeting1, meeting2],
            excludingEmail: "me@company.com",
            excludingDisplayName: "You User"
        )

        XCTAssertEqual(profiles.count, 2)
        XCTAssertEqual(profiles[0].id, "alex.rivera@acme.com")
        XCTAssertEqual(profiles[0].displayName, "Alex Rivera")
        XCTAssertEqual(profiles[0].meetingCount, 2)
        XCTAssertEqual(profiles[0].totalDurationSeconds, 3000)
        XCTAssertEqual(profiles[0].lastMeetingDate, now)
        XCTAssertEqual(profiles[0].initials, "AR")

        XCTAssertEqual(profiles[1].id, "sam.patel@acme.com")
        XCTAssertEqual(profiles[1].displayName, "Sam Patel")
        XCTAssertEqual(profiles[1].meetingCount, 1)
    }

    func testBuildMergesNewerNameOnlyMeetingIntoOlderEmailProfileAndIncludesEmailOnlyOrganizers() {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let older = now.addingTimeInterval(-7200)

        let newerNameOnly = PeopleDirectoryBuilder.MeetingInput(
            id: UUID(),
            startedAt: now,
            durationSeconds: 900,
            organizerName: "jamie@example.com",
            attendeeNames: ["Ada Lovelace"],
            attendeeEmails: ["me@company.com"],
            isActive: false
        )
        let olderWithEmail = PeopleDirectoryBuilder.MeetingInput(
            id: UUID(),
            startedAt: older,
            durationSeconds: 1800,
            organizerName: nil,
            attendeeNames: ["Ada Lovelace"],
            attendeeEmails: ["ada.lovelace@example.com"],
            isActive: false
        )

        let profiles = PeopleDirectoryBuilder.build(
            from: [newerNameOnly, olderWithEmail],
            excludingEmail: "me@company.com"
        )

        XCTAssertEqual(profiles.count, 2)
        let ada = profiles.first(where: { $0.id == "ada.lovelace@example.com" })
        XCTAssertEqual(ada?.meetingCount, 2)
        XCTAssertEqual(ada?.totalDurationSeconds, 2700)

        let jamie = profiles.first(where: { $0.id == "jamie@example.com" })
        XCTAssertEqual(jamie?.meetingCount, 1)
    }

    func testGravatarURLUsesSHA256AndDefault404() {
        let url = PersonAvatarManager.gravatarURL(for: "  Alice@Example.com ", pixelSize: 128)
        XCTAssertNotNil(url)
        XCTAssertEqual(url?.scheme, "https")
        XCTAssertEqual(url?.host, "www.gravatar.com")
        XCTAssertTrue(url?.absoluteString.contains("s=128&d=404") == true)
        XCTAssertNil(PersonAvatarManager.gravatarURL(for: "not-an-email"))
    }

    func testCustomPhotoUploadOverridesGravatarAndRevertsOnRemoval() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PeopleDirectoryTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let gravatarPNG = makePNGData(width: 96, height: 96, color: (30, 120, 220, 255))
        let manager = PersonAvatarManager(
            storageDirectory: tempRoot.appendingPathComponent("people-avatars", isDirectory: true),
            gravatarFetcher: { _ in gravatarPNG }
        )

        let email = "jamie@example.com"
        manager.prefetch(emails: [email], allowGravatar: true)
        for _ in 0..<40 where manager.image(for: email) == nil {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNotNil(manager.image(for: email))
        XCTAssertFalse(manager.hasCustomPhoto(for: email))

        let customFile = tempRoot.appendingPathComponent("jamie-custom.png")
        try makePNGData(width: 256, height: 256, color: (220, 60, 40, 255)).write(to: customFile)

        XCTAssertTrue(manager.uploadCustomPhoto(from: customFile, for: email))
        XCTAssertTrue(manager.hasCustomPhoto(for: email))
        XCTAssertNotNil(manager.image(for: email))

        manager.removeCustomPhoto(for: email, allowGravatar: false)
        XCTAssertFalse(manager.hasCustomPhoto(for: email))
    }

    func testPrefetchRespectsAllowGravatarFalse() async throws {
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("PeopleDirectoryNoGravatar-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        final class Counter: @unchecked Sendable {
            var count = 0
        }
        let counter = Counter()
        let manager = PersonAvatarManager(
            storageDirectory: tempRoot,
            gravatarFetcher: { _ in
                counter.count += 1
                return nil
            }
        )

        manager.prefetch(emails: ["private@example.com"], allowGravatar: false)
        try? await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(counter.count, 0)
    }

    private func makePNGData(
        width: Int,
        height: Int,
        color: (UInt8, UInt8, UInt8, UInt8)
    ) -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for i in stride(from: 0, to: pixels.count, by: 4) {
            pixels[i] = color.0
            pixels[i + 1] = color.1
            pixels[i + 2] = color.2
            pixels[i + 3] = color.3
        }
        let context = CGContext(
            data: &pixels,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        )!
        let cgImage = context.makeImage()!
        let output = NSMutableData()
        let destination = CGImageDestinationCreateWithData(output, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, cgImage, nil)
        CGImageDestinationFinalize(destination)
        return output as Data
    }
}
