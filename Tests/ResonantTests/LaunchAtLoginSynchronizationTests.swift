import Defaults
import XCTest
@testable import Resonant

@MainActor
final class LaunchAtLoginSynchronizationTests: XCTestCase {
    private var originalDefault = false

    override func setUp() async throws {
        originalDefault = Defaults[.launchAtLogin]
        Defaults[.launchAtLogin] = false
    }

    override func tearDown() async throws {
        Defaults[.launchAtLogin] = originalDefault
    }

    func testDelayedStatusDoesNotUndoANewerUserChange() async {
        let entered = expectation(description: "status read started")
        let release = DispatchSemaphore(value: 0)
        let writes = LoginWrites()
        let settings = SettingsManager(launchAtLoginAccess: .init(
            read: {
                entered.fulfill()
                release.wait()
                return false
            },
            write: { writes.values.append($0) }
        ))

        let sync = settings.synchronizeLaunchAtLoginState()
        await fulfillment(of: [entered], timeout: 2)
        settings.launchAtLogin = true
        release.signal()
        await sync.value

        XCTAssertTrue(settings.launchAtLogin)
        XCTAssertTrue(Defaults[.launchAtLogin])
        XCTAssertEqual(writes.values, [true])
    }

    func testChangingBackToTheOriginalValueStillInvalidatesTheRead() async {
        let entered = expectation(description: "status read started")
        let release = DispatchSemaphore(value: 0)
        let writes = LoginWrites()
        let settings = SettingsManager(launchAtLoginAccess: .init(
            read: {
                entered.fulfill()
                release.wait()
                return true
            },
            write: { writes.values.append($0) }
        ))

        let sync = settings.synchronizeLaunchAtLoginState()
        await fulfillment(of: [entered], timeout: 2)
        settings.launchAtLogin = true
        settings.launchAtLogin = false
        release.signal()
        await sync.value

        XCTAssertFalse(settings.launchAtLogin)
        XCTAssertFalse(Defaults[.launchAtLogin])
        XCTAssertEqual(writes.values, [true, false])
    }

    func testNewerSyncWinsAndStatusRefreshDoesNotRegisterAgain() async {
        let entered = expectation(description: "first status read started")
        let release = DispatchSemaphore(value: 0)
        let calls = LoginReadCalls()
        let writes = LoginWrites()
        let settings = SettingsManager(launchAtLoginAccess: .init(
            read: {
                XCTAssertFalse(Thread.isMainThread)
                if calls.next() == 1 {
                    entered.fulfill()
                    release.wait()
                    return false
                }
                return true
            },
            write: { writes.values.append($0) }
        ))

        let old = settings.synchronizeLaunchAtLoginState()
        await fulfillment(of: [entered], timeout: 2)
        await settings.synchronizeLaunchAtLoginState().value
        release.signal()
        await old.value

        XCTAssertTrue(settings.launchAtLogin)
        XCTAssertTrue(Defaults[.launchAtLogin])
        XCTAssertTrue(writes.values.isEmpty, "reading status must not re-register the login item")
    }

    func testCancelledSyncDoesNotApplyItsResult() async {
        let writes = LoginWrites()
        let settings = SettingsManager(launchAtLoginAccess: .init(
            read: { true },
            write: { writes.values.append($0) }
        ))
        let task = settings.synchronizeLaunchAtLoginState()
        task.cancel()
        await task.value

        XCTAssertFalse(settings.launchAtLogin)
        XCTAssertFalse(Defaults[.launchAtLogin])
        XCTAssertTrue(writes.values.isEmpty)
    }
}

@MainActor
private final class LoginWrites {
    var values: [Bool] = []
}

private final class LoginReadCalls: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}
