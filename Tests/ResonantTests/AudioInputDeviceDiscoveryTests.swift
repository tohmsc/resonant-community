import XCTest
import os
@testable import Resonant

@MainActor
final class AudioInputDeviceDiscoveryTests: XCTestCase {
    func testSlowDiscoveryLeavesMainActorResponsiveAndDiscardsSupersededSnapshot() async {
        let entered = expectation(description: "discovery entered")
        let release = DispatchSemaphore(value: 0)
        let calls = OSAllocatedUnfairLock(initialState: (count: 0, ranOnMain: false))
        let old = AudioInputDevice(id: "old", name: "Disconnected", isSystemDefault: true, isBuiltIn: false)
        let current = AudioInputDevice(id: "current", name: "Connected", isSystemDefault: true, isBuiltIn: false)
        let manager = AudioInputDeviceManager(deviceProvider: {
            let call = calls.withLock {
                $0.count += 1
                $0.ranOnMain = $0.ranOnMain || Thread.isMainThread
                return $0.count
            }
            if call == 1 {
                entered.fulfill()
                _ = release.wait(timeout: .now() + 5)
                return [old]
            }
            return [current]
        }, lidStateProvider: { false }, observeHardware: false)
        var published: [[String]] = []
        var hardwareNotifications = 0
        manager.onSnapshotChanged = {
            XCTAssertTrue(Thread.isMainThread)
            published.append(manager.devices.map(\.id))
        }
        manager.onHardwareChange = {
            XCTAssertTrue(Thread.isMainThread)
            hardwareNotifications += 1
        }
        defer {
            release.signal()
            manager.onSnapshotChanged = nil
            manager.onHardwareChange = nil
        }

        await fulfillment(of: [entered], timeout: 2)
        // This main-actor work completes while the hardware service is blocked.
        XCTAssertFalse(manager.hasRefreshed)
        XCTAssertTrue(manager.devices.isEmpty)
        for _ in 0..<100 { manager.requestRefresh(hardwareChanged: true) }
        release.signal()
        await manager.refresh()

        XCTAssertEqual(calls.withLock { $0.count }, 2)
        XCTAssertFalse(calls.withLock { $0.ranOnMain })
        XCTAssertEqual(published, [["current"]])
        XCTAssertEqual(hardwareNotifications, 1)
        XCTAssertEqual(manager.devices, [current])
        XCTAssertTrue(manager.hasRefreshed)
    }

    func testAwaitedRefreshReadsNewLidAndDeviceState() async {
        let mac = AudioInputDevice(id: "mac", name: "Mac", isSystemDefault: true, isBuiltIn: true)
        let hardware = OSAllocatedUnfairLock(initialState: (devices: [mac], closed: false))
        let manager = AudioInputDeviceManager(
            deviceProvider: { hardware.withLock { $0.devices } },
            lidStateProvider: { hardware.withLock { $0.closed } }, observeHardware: false
        )
        await manager.refresh()
        XCTAssertEqual(manager.devices, [mac])
        XCTAssertFalse(manager.isLidClosed)

        hardware.withLock { $0 = ([], true) }
        await manager.refresh()
        XCTAssertTrue(manager.devices.isEmpty)
        XCTAssertTrue(manager.isLidClosed)
    }
}
