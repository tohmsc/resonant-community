import XCTest
@testable import Resonant

/// APPLE-IOS-BM: a burst of browser AX events triggers at most one
/// focused-window read in flight plus one follow-up.
final class BrowserURLObserverCoalescingTests: XCTestCase {
    func testFirstRequestStartsARefresh() {
        var refresh = CoalescedRefresh()
        XCTAssertFalse(refresh.isRunning)
        XCTAssertTrue(refresh.request())
        XCTAssertTrue(refresh.isRunning)
    }

    func testQuietRefreshFinishesWithoutFollowUp() {
        var refresh = CoalescedRefresh()
        _ = refresh.request()
        XCTAssertFalse(refresh.finish())
        XCTAssertFalse(refresh.isRunning)
        XCTAssertTrue(refresh.request(), "An idle refresh starts right away")
    }

    func testBurstDuringARefreshCollapsesIntoOneFollowUp() {
        var refresh = CoalescedRefresh()
        XCTAssertTrue(refresh.request())
        for _ in 0..<50 {
            XCTAssertFalse(refresh.request())
        }

        XCTAssertTrue(refresh.finish(), "Events during the read need one more read")
        XCTAssertTrue(refresh.isRunning)
        XCTAssertFalse(refresh.finish(), "Nothing arrived during the follow-up")
        XCTAssertFalse(refresh.isRunning)
    }

    func testEventsDuringTheFollowUpGetTheirOwnRead() {
        var refresh = CoalescedRefresh()
        _ = refresh.request()
        _ = refresh.request()
        XCTAssertTrue(refresh.finish())
        XCTAssertFalse(refresh.request())
        XCTAssertTrue(refresh.finish())
        XCTAssertFalse(refresh.finish())
    }
}
