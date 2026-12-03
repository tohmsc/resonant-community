import ApplicationServices
import CoreML
import os
import XCTest
@testable import Resonant

/// Pins the fixes for crash groups reported in Sentry (`apple-ios`). Each test
/// feeds the input that used to trap.
final class CrashRegressionTests: XCTestCase {
    // MARK: - APPLE-IOS-HA / TH: non-finite AX geometry

    func testFrameBucketMatchesPreviousFormulaForOrdinaryGeometry() {
        let position = CGPoint(x: 812, y: 455)
        let size = CGSize(width: 640, height: 38)
        let previous = [
            Int((position.x / 80).rounded()),
            Int((position.y / 80).rounded()),
            Int((size.width / 80).rounded()),
            Int((size.height / 40).rounded()),
        ].map(String.init).joined(separator: ":")

        XCTAssertEqual(AXGeometry.frameBucket(position: position, size: size), previous)
        // Off-screen-left element on a secondary display; -0.5 rounds away from zero.
        XCTAssertEqual(
            AXGeometry.frameBucket(position: CGPoint(x: -1_710, y: -40), size: CGSize(width: 0, height: 0)),
            "-21:-1:0:0"
        )
    }

    func testFrameBucketRejectsValuesThatUsedToTrap() {
        let size = CGSize(width: 640, height: 38)
        XCTAssertNil(AXGeometry.frameBucket(position: CGPoint(x: CGFloat.nan, y: 10), size: size))
        XCTAssertNil(AXGeometry.frameBucket(position: CGPoint(x: 10, y: CGFloat.infinity), size: size))
        XCTAssertNil(AXGeometry.frameBucket(position: .zero, size: CGSize(width: -CGFloat.infinity, height: 1)))
        XCTAssertNil(AXGeometry.frameBucket(position: .zero, size: CGSize(width: 1, height: CGFloat.nan)))
        XCTAssertNil(AXGeometry.frameBucket(position: CGPoint(x: 1e30, y: 0), size: size))
    }

    func testRoundedIntIsNilWhereIntWouldTrap() {
        XCTAssertEqual(AXGeometry.roundedInt(12.5), 13)
        XCTAssertEqual(AXGeometry.roundedInt(-0.4), 0)
        XCTAssertNil(AXGeometry.roundedInt(.nan))
        XCTAssertNil(AXGeometry.roundedInt(.infinity))
        XCTAssertNil(AXGeometry.roundedInt(CGFloat(Double(Int.max) * 2)))
    }

    func testAXValueDecodingDropsNonFiniteGeometry() {
        var nanPoint = CGPoint(x: CGFloat.nan, y: 4)
        var point = CGPoint(x: 3, y: 4)
        var infiniteSize = CGSize(width: 5, height: CGFloat.infinity)
        var size = CGSize(width: 5, height: 6)

        XCTAssertNil(AXGeometry.point(from: AXValueCreate(.cgPoint, &nanPoint)))
        XCTAssertEqual(AXGeometry.point(from: AXValueCreate(.cgPoint, &point)), point)
        XCTAssertNil(AXGeometry.size(from: AXValueCreate(.cgSize, &infiniteSize)))
        XCTAssertEqual(AXGeometry.size(from: AXValueCreate(.cgSize, &size)), size)

        // A value of the wrong AX type, or no AXValue at all, is not geometry.
        XCTAssertNil(AXGeometry.point(from: AXValueCreate(.cgSize, &size)))
        XCTAssertNil(AXGeometry.size(from: "not geometry" as NSString))
        XCTAssertNil(AXGeometry.point(from: nil))
    }

    // MARK: - APPLE-IOS-YN / Y9: AX walks into our own process

    func testTreeWalkNeverVisitsOwnProcess() {
        let ownApplication = AXUIElementCreateApplication(ProcessInfo.processInfo.processIdentifier)
        var visited = 0

        ContextExtractor.walkTree(element: ownApplication, depth: 0, maxDepth: 4) { _ in
            visited += 1
            return true
        }

        XCTAssertEqual(visited, 0)
        XCTAssertTrue(ContextExtractor.isOwnProcess(ProcessInfo.processInfo.processIdentifier))
        XCTAssertFalse(ContextExtractor.isOwnProcess(1))
    }

    // MARK: - APPLE-IOS-YH: system-defined event payloads

    func testSystemDefinedKeyDataKeepsLowBitsOfWideData1() {
        // Fn/Globe key-down packed in the low 32 bits, with high bits set:
        // `Int32(data1)` trapped on this.
        let data1 = Int(bitPattern: 0x0000_0001_00B3_0A00)
        let rawData = HotkeyManager.systemDefinedKeyData(data1)

        XCTAssertEqual(rawData, 0x00B3_0A00)
        XCTAssertEqual(UInt16((rawData & 0xFFFF_0000) >> 16), 0xB3)
        XCTAssertEqual(UInt8((rawData & 0x0000_FF00) >> 8), 0x0A)
    }

    func testSystemDefinedKeyDataMatchesPreviousDecodingInInt32Range() {
        for data1 in [0, 0x00B3_0A00, 0x003F_0B00, -1, Int(Int32.min), Int(Int32.max)] {
            XCTAssertEqual(
                HotkeyManager.systemDefinedKeyData(data1),
                UInt32(bitPattern: Int32(data1)),
                "data1 \(data1)"
            )
        }
    }

    func testEventKeyCodeOutsideUInt16MatchesNoKey() {
        XCTAssertEqual(HotkeyManager.eventKeyCode(49), 49)
        XCTAssertEqual(HotkeyManager.eventKeyCode(63), 63)
        XCTAssertEqual(HotkeyManager.eventKeyCode(-1), .max)
        XCTAssertEqual(HotkeyManager.eventKeyCode(70_000), .max)
    }

    // MARK: - APPLE-IOS-J6: Qwen3 on macOS 27

    @available(macOS 15, *)
    func testQwen3StaysOffTheGPUOnMacOS27() {
        func units(_ major: Int) -> MLComputeUnits {
            Qwen3AsrModels.defaultComputeUnits(
                operatingSystemVersion: OperatingSystemVersion(majorVersion: major, minorVersion: 0, patchVersion: 1)
            )
        }

        XCTAssertEqual(units(15), .all)
        XCTAssertEqual(units(26), .all)
        XCTAssertEqual(units(27), .cpuAndNeuralEngine)
        XCTAssertEqual(units(28), .cpuAndNeuralEngine)
    }

    func testCoreAudioMeetingAudioSignalSourceLifecycleStressDoesNotDeadlockOrCrash() {
        for _ in 0..<10 {
            let source = CoreAudioMeetingAudioSignalSource()
            _ = source.currentValue()
        }
    }

    @MainActor
    func testBrowserURLChangeObserverDeallocatesCleanlyAfterStartStop() async {
        weak var weakObserver: BrowserURLChangeObserver?
        do {
            let observer = BrowserURLChangeObserver()
            weakObserver = observer
            observer.start()
            await Task.yield()
            observer.stop()
        }
        await Task.yield()
        XCTAssertNil(weakObserver)
    }

    @MainActor
    func testBrowserURLChangeObserverOffMainDeinitRetainsContextUntilMainSourceRemoved() async throws {
        struct Subject {
            let box: OSAllocatedUnfairLock<BrowserURLChangeObserver?>
            weak var observer: BrowserURLChangeObserver?
            weak var context: AnyObject?
            let source: CFRunLoopSource
        }

        @MainActor
        func makeSubject() throws -> Subject {
            let observer = BrowserURLChangeObserver()
            let installed = try XCTUnwrap(observer.installEntryForTesting(pid: getpid()))
            return Subject(
                box: OSAllocatedUnfairLock(initialState: observer),
                observer: observer,
                context: installed.context,
                source: installed.source
            )
        }

        let subject = try makeSubject()
        XCTAssertTrue(CFRunLoopContainsSource(CFRunLoopGetMain(), subject.source, .defaultMode))

        let deinitDone = DispatchSemaphore(value: 0)
        let box = subject.box
        let ranOffMain = OSAllocatedUnfairLock(initialState: false)
        DispatchQueue.global(qos: .userInitiated).async {
            ranOffMain.withLock { $0 = !Thread.isMainThread }
            box.withLock { $0 = nil }
            deinitDone.signal()
        }

        XCTAssertEqual(deinitDone.wait(timeout: .now() + 5), .success)
        XCTAssertTrue(ranOffMain.withLock { $0 })
        XCTAssertNil(subject.observer)
        XCTAssertTrue(CFRunLoopContainsSource(CFRunLoopGetMain(), subject.source, .defaultMode))

        BrowserURLChangeObserver.drainRegistrationQueueForTesting()
        XCTAssertNotNil(subject.context)

        let mainDetached = expectation(description: "main queue detached AXObserver run loop source")
        DispatchQueue.main.async {
            mainDetached.fulfill()
        }
        await fulfillment(of: [mainDetached], timeout: 5)

        XCTAssertFalse(CFRunLoopContainsSource(CFRunLoopGetMain(), subject.source, .defaultMode))
        BrowserURLChangeObserver.drainRegistrationQueueForTesting()
        XCTAssertNil(subject.context)
    }

    @MainActor
    func testHotkeyManagerDeallocatesCleanlyWithoutTeardownAfterReconfigure() async {
        for _ in 0..<5 {
            weak var weakManager: HotkeyManager?
            do {
                let manager = HotkeyManager()
                weakManager = manager
                manager.reconfigure(triggers: [.fn], mode: .hold, holdToTalkLockEnabled: true)
                manager.reconfigure(triggers: [.rightOption], mode: .hold, holdToTalkLockEnabled: true)
            }
            await Task.yield()
            XCTAssertNil(weakManager)
        }
    }

    @MainActor
    func testHotkeyCallbackContextStaysAliveAcrossTimedOutTeardownAndReleasesAfterDrain() async throws {
        let inputLoop = InputRunLoopThread(name: "test.hotkey.timeout.drain", syncTimeout: 0.05)
        let callbackEntered = DispatchSemaphore(value: 0)
        let releaseCallback = DispatchSemaphore(value: 0)
        let queuedMainTaskFinished = expectation(description: "queued main task ran after teardown")
        weak var weakContext: InputCallbackContext?
        var retainedPointerValue: UInt = 0
        let queuedMainTaskRanAfterTeardown = OSAllocatedUnfairLock(initialState: false)

        do {
            var manager: HotkeyManager? = HotkeyManager()
            let context = InputCallbackContext(
                manager: manager!,
                spaceChordSuppressionState: SpaceChordSuppressionState(),
                triggerDownOffMainHandler: OSAllocatedUnfairLock(initialState: nil)
            )
            weakContext = context
            let handle = RetainedCallbackHandle(retaining: context)
            retainedPointerValue = UInt(bitPattern: handle.opaquePointer)

            // Capture inputLoop's run loop and simulate an active stalled callback on it.
            var runLoopRef: CFRunLoop?
            XCTAssertTrue(inputLoop.performSync { runLoopRef = $0 })
            let targetLoop = try XCTUnwrap(runLoopRef)

            let pointerAddress = retainedPointerValue
            CFRunLoopPerformBlock(targetLoop, CFRunLoopMode.defaultMode.rawValue) {
                guard let raw = UnsafeMutableRawPointer(bitPattern: pointerAddress) else {
                    XCTFail("Missing callback context pointer")
                    return
                }
                let ctx = Unmanaged<InputCallbackContext>.fromOpaque(raw).takeUnretainedValue()
                Task { @MainActor [weak manager = ctx.activeManager(), ctx] in
                    defer { queuedMainTaskFinished.fulfill() }
                    guard !ctx.isInvalidated, manager != nil else { return }
                    queuedMainTaskRanAfterTeardown.withLock { $0 = true }
                }
                callbackEntered.signal()
                _ = releaseCallback.wait(timeout: .now() + 5)
                XCTAssertNil(ctx.activeManager(), "Manager access after teardown invalidation must return nil safely")
                XCTAssertTrue(ctx.isInvalidated)
            }
            CFRunLoopWakeUp(targetLoop)
            // Block @MainActor synchronously so the queued Task stays pending until after detach invalidates `context`.
            XCTAssertEqual(callbackEntered.wait(timeout: .now() + 2), .success)

            var sourceCtx = CFRunLoopSourceContext()
            let source = try XCTUnwrap(CFRunLoopSourceCreate(kCFAllocatorDefault, 0, &sourceCtx))

            // Teardown times out in 50ms while callback is still active -> must keep context alive until drain.
            HotkeyManager.detachEventTap(
                tap: nil,
                source: source,
                context: context,
                handle: handle,
                inputRunLoop: inputLoop
            )
            manager = nil
        }

        // While the input thread is STILL inside the callback, `weakContext` must remain alive.
        XCTAssertNotNil(weakContext)
        XCTAssertTrue(weakContext?.isInvalidated == true)

        releaseCallback.signal()

        let drained = expectation(description: "queued teardown block released handle")
        XCTAssertTrue(inputLoop.performSync { _ in
            drained.fulfill()
        })
        await fulfillment(of: [drained, queuedMainTaskFinished], timeout: 2)
        await Task.yield()
        inputLoop.stop()

        XCTAssertFalse(queuedMainTaskRanAfterTeardown.withLock { $0 })
        XCTAssertNil(weakContext, "Context must be released once the queued teardown block completes")
    }
}
