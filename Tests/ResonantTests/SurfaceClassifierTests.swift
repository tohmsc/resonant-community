import XCTest
@testable import Resonant

final class SurfaceClassifierTests: XCTestCase {
    func testAppleMessagesBundleClassifiesAsChat() {
        let surface = SurfaceClassifier.classify(
            appName: "Messages",
            bundleId: "com.apple.MobileSMS",
            windowTitle: "Gmail thread with Alice",
            browserURL: nil
        )
        XCTAssertEqual(surface.kind, .chat)
    }

    func testKnownTaskSubdomainMatchesAndBeatsTitleNeedles() {
        let jira = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Inbox planning",
            browserURL: "https://acme.atlassian.net/browse/RES-42"
        )
        XCTAssertEqual(jira.kind, .task)

        let github = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Fix Gmail sync bug",
            browserURL: "https://github.com/resonantcom/parakeet-swift/pull/111"
        )
        XCTAssertEqual(github.kind, .task)
    }

    func testUnknownBrowserHostDoesNotFalseMatchGenericWordsInTitle() {
        let surface = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Memory threads and word count across pages",
            browserURL: "https://example.org/article"
        )
        XCTAssertEqual(surface.kind, .browser)
    }

    func testTier3FallbacksMatchMixedCaseSocialTitleAndWebmailAccountTitle() {
        let social = SurfaceClassifier.classify(
            appName: "Safari",
            bundleId: "com.apple.Safari",
            windowTitle: "Thread reply - Threads",
            browserURL: "https://example.org/post"
        )
        XCTAssertEqual(social.kind, .social)

        let webmail = SurfaceClassifier.classify(
            appName: "Safari",
            bundleId: "com.apple.Safari",
            windowTitle: "Inbox - alice@acme.com - Acme Mail",
            browserURL: "https://example.org/mail"
        )
        XCTAssertEqual(webmail.kind, .email)
    }

    func testApplePagesAndNewTeamsBundleIDsClassifyCorrectly() {
        let pages = SurfaceClassifier.classify(
            appName: "Pages",
            bundleId: "com.apple.iWork.Pages",
            windowTitle: "Untitled",
            browserURL: nil
        )
        XCTAssertEqual(pages.kind, .docs)
        XCTAssertEqual(pages.fieldKind, .richText)

        let teams = SurfaceClassifier.classify(
            appName: "Microsoft Teams",
            bundleId: "com.microsoft.teams2",
            windowTitle: "Gmail discussion",
            browserURL: nil
        )
        XCTAssertEqual(teams.kind, .chat)
    }
}
