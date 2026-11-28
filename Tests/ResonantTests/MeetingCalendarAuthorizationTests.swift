import XCTest
@testable import Resonant

@MainActor
final class MeetingCalendarAuthorizationTests: XCTestCase {
    func testBackgroundRefreshNeverRequestsUndeterminedPermission() async {
        var requests = 0
        let authorization = MeetingCalendarAuthorization(
            readStatus: { .notDetermined },
            requestAccess: { requests += 1; return false }
        )
        for _ in 0..<100 {
            let granted = await authorization.requestIfNeeded()
            XCTAssertFalse(granted)
        }
        XCTAssertEqual(requests, 0)
    }

    func testFailedPromptDoesNotLoopButExplicitRetryIsAllowed() async {
        var requests = 0
        let authorization = MeetingCalendarAuthorization(
            readStatus: { .notDetermined },
            requestAccess: { requests += 1; return false }
        )
        let first = await authorization.requestIfNeeded(userInitiated: true)
        XCTAssertFalse(first)
        // EventKit can report NO, leave permission undetermined, and emit
        // store-change notifications. None may prompt again.
        for _ in 0..<100 { _ = await authorization.requestIfNeeded() }
        XCTAssertEqual(requests, 1)
        _ = await authorization.requestIfNeeded(userInitiated: true)
        XCTAssertEqual(requests, 2)
    }

    func testConcurrentConnectionActionsShareOnePrompt() async {
        var requests = 0
        var completion: CheckedContinuation<Bool, Never>?
        let started = expectation(description: "permission prompt started")
        let secondStarted = expectation(description: "second connection action started")
        let authorization = MeetingCalendarAuthorization(
            readStatus: { .notDetermined },
            requestAccess: {
                requests += 1
                return await withCheckedContinuation {
                    completion = $0
                    started.fulfill()
                }
            }
        )
        let first = Task { await authorization.requestIfNeeded(userInitiated: true) }
        await fulfillment(of: [started], timeout: 2)
        let second = Task {
            secondStarted.fulfill()
            return await authorization.requestIfNeeded(userInitiated: true)
        }
        await fulfillment(of: [secondStarted], timeout: 2)
        let passive = await authorization.requestIfNeeded()
        XCTAssertFalse(passive, "background refresh does not await the open prompt")
        XCTAssertEqual(requests, 1)
        completion?.resume(returning: true)
        let results = await (first.value, second.value)
        XCTAssertTrue(results.0)
        XCTAssertTrue(results.1)
        XCTAssertEqual(requests, 1)
    }

    func testExternalPermissionChangeIsObservedWithoutPrompting() async {
        var status = MeetingCalendarAuthorizationStatus.denied
        var requests = 0
        let authorization = MeetingCalendarAuthorization(
            readStatus: { status },
            requestAccess: { requests += 1; return true }
        )
        let denied = await authorization.requestIfNeeded(userInitiated: true)
        XCTAssertFalse(denied)
        status = .authorized
        let granted = await authorization.requestIfNeeded()
        XCTAssertTrue(granted)
        XCTAssertEqual(requests, 0)
    }
}
