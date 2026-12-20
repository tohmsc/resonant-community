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

    func testDomainBoundaryClassificationPreventsDropboxAndLookalikeMatches() {
        let nonSocialCases: [(String, String)] = [
            ("https://www.dropbox.com/home", "Home - Dropbox"),
            ("https://box.com/files", "All Files - Box"),
            ("https://www.netflix.com/browse", "Home - Netflix"),
            ("https://www.slackware.org/", "Slackware Linux"),
            ("https://example.org/music", "Discordant notes"),
            ("https://x.com.evil.example/post", "Feed"),
            ("https://mythreads.net/post", "Notes"),
        ]
        for (url, title) in nonSocialCases {
            let surface = SurfaceClassifier.classify(
                appName: "Google Chrome",
                bundleId: "com.google.Chrome",
                windowTitle: title,
                browserURL: url
            )
            XCTAssertEqual(surface.kind, .browser, "Unexpected surface kind for \(url)")
        }

        let xHome = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Home / X",
            browserURL: "https://x.com/home"
        )
        XCTAssertEqual(xHome.kind, .social)
        XCTAssertEqual(xHome.siteName, "X")

        let xSubdomain = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Post",
            browserURL: "https://mobile.x.com/post/1"
        )
        XCTAssertEqual(xSubdomain.kind, .social)

        let slackSubdomain = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "General",
            browserURL: "https://myteam.slack.com/messages"
        )
        XCTAssertEqual(slackSubdomain.kind, .chat)
        XCTAssertEqual(slackSubdomain.siteName, "Slack")

        let lookalikeSite = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "Page",
            browserURL: "https://mail.google.com.evil.example/inbox"
        )
        XCTAssertNotEqual(lookalikeSite.siteName, "Gmail")

        for (url, title) in [
            ("https://keep.google.com/", "Google Keep"),
            ("https://calendar.google.com/calendar/u/0/r", "Google Calendar"),
            ("https://gemini.google.com/app", "Gemini"),
        ] {
            let googleApp = SurfaceClassifier.classify(
                appName: "Google Chrome",
                bundleId: "com.google.Chrome",
                windowTitle: title,
                browserURL: url
            )
            XCTAssertEqual(googleApp.kind, .browser, "Expected .browser for \(url)")
        }

        let googleSearch = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "test - Google Search",
            browserURL: "https://www.google.com/search?q=test"
        )
        XCTAssertEqual(googleSearch.kind, .search)

        let ddgSearch = SurfaceClassifier.classify(
            appName: "Google Chrome",
            bundleId: "com.google.Chrome",
            windowTitle: "test at DuckDuckGo",
            browserURL: "https://duckduckgo.com/?q=test"
        )
        XCTAssertEqual(ddgSearch.kind, .search)
    }
}
