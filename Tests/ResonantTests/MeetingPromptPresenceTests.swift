import XCTest
@testable import Resonant

/// APPLE-IOS-B6: launch and every meeting-detection sync clear the prompt;
/// only a clear with a prompt possibly outstanding pays the XPC round trip.
@MainActor
final class MeetingPromptPresenceTests: XCTestCase {
    func testFirstClearAfterLaunchRemoves() {
        // A prompt posted before the last quit can still be on screen.
        var presence = MeetingPromptNotifier.PromptPresence()
        XCTAssertTrue(presence.clear())
    }

    func testRepeatedClearsSkipTheRemoval() {
        var presence = MeetingPromptNotifier.PromptPresence()
        _ = presence.clear()
        for _ in 0..<5 {
            XCTAssertFalse(presence.clear())
        }
    }

    func testClearAfterAPromptWentOutRemovesAgain() {
        var presence = MeetingPromptNotifier.PromptPresence()
        _ = presence.clear()
        presence.posted()
        XCTAssertTrue(presence.clear())
        XCTAssertFalse(presence.clear())
    }

    func testEveryClearIsCountedEvenWithNothingToRemove() {
        // A delivery suspended in its removal compares this count to notice
        // a clear that arrived meanwhile, whether or not it removed anything.
        var presence = MeetingPromptNotifier.PromptPresence()
        let before = presence.clearCount
        _ = presence.clear()
        _ = presence.clear()
        XCTAssertEqual(presence.clearCount, before + 2)
    }
}
