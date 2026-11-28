import os
import XCTest
@testable import Resonant

final class MeetingSharedModelStoreTests: XCTestCase {

    private enum TestLoaderError: Error {
        case simulatedFailure
    }

    private final class CounterBox: @unchecked Sendable {
        private let lock = OSAllocatedUnfairLock(initialState: 0)

        func increment() -> Int {
            lock.withLock { count in
                count += 1
                return count
            }
        }

        var value: Int {
            lock.withLock { $0 }
        }
    }

    func testConcurrentAcquiresCoalesceIntoSingleLoadAndRefCountRelease() async throws {
        let loads = CounterBox()
        let slot = MeetingSharedResourceSlot<String> {
            let invocation = loads.increment()
            try await Task.sleep(for: .milliseconds(30))
            return "weights-v\(invocation)"
        }

        async let a = slot.acquire()
        async let b = slot.acquire()
        async let c = slot.acquire()
        async let d = slot.acquire()

        let results = try await [a, b, c, d]
        XCTAssertEqual(results, ["weights-v1", "weights-v1", "weights-v1", "weights-v1"])
        XCTAssertEqual(loads.value, 1)

        let refsAfterAcquire = await slot.currentRefCount
        XCTAssertEqual(refsAfterAcquire, 4)

        await slot.release()
        await slot.release()
        await slot.release()
        let refsAtOne = await slot.currentRefCount
        let stillCached = await slot.hasCachedValue
        XCTAssertEqual(refsAtOne, 1)
        XCTAssertTrue(stillCached)

        await slot.release()
        let refsAtZero = await slot.currentRefCount
        let cachedAfterZero = await slot.hasCachedValue
        XCTAssertEqual(refsAtZero, 0)
        XCTAssertFalse(cachedAfterZero)

        let reloaded = try await slot.acquire()
        XCTAssertEqual(reloaded, "weights-v2")
        XCTAssertEqual(loads.value, 2)
        await slot.release()
    }

    func testFailedLoadClearsInflightTaskSoRetrySucceeds() async throws {
        let attempts = CounterBox()
        let slot = MeetingSharedResourceSlot<String> {
            let attempt = attempts.increment()
            if attempt == 1 {
                throw TestLoaderError.simulatedFailure
            }
            return "recovered-\(attempt)"
        }

        do {
            _ = try await slot.acquire()
            XCTFail("Expected first acquire to throw")
        } catch is TestLoaderError {
            // Expected
        }

        let refsAfterFailure = await slot.currentRefCount
        XCTAssertEqual(refsAfterFailure, 0)

        let secondAttempt = try await slot.acquire()
        XCTAssertEqual(secondAttempt, "recovered-2")
        XCTAssertEqual(attempts.value, 2)
        await slot.release()
    }

    func testExternalValueIsSharedWithoutLoadingAndClearedWhenUnregistered() async throws {
        let loads = CounterBox()
        let slot = MeetingSharedResourceSlot<String> {
            _ = loads.increment()
            return "disk-loaded"
        }

        await slot.registerExternalValue("dictation-shared")
        let acquired = try await slot.acquire()
        XCTAssertEqual(acquired, "dictation-shared")
        XCTAssertEqual(loads.value, 0)

        await slot.release()
        let stillHasExternal = await slot.hasCachedValue
        XCTAssertTrue(stillHasExternal)

        await slot.registerExternalValue(nil)
        let clearedAfterUnregister = await slot.hasCachedValue
        XCTAssertFalse(clearedAfterUnregister)

        let loadedFromScratch = try await slot.acquire()
        XCTAssertEqual(loadedFromScratch, "disk-loaded")
        XCTAssertEqual(loads.value, 1)
        await slot.release()
    }
}
