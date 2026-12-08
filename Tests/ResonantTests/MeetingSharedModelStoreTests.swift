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

    func testOnEvictRunsOnlyAfterFinalHolderReleasesAndOnInvalidation() async throws {
        let evicted = OSAllocatedUnfairLock(initialState: [String]())
        let loads = CounterBox()
        let slot = MeetingSharedResourceSlot<String>(
            loader: {
                "handle-\(loads.increment())"
            },
            onEvict: { value in
                evicted.withLock { $0.append(value) }
            }
        )

        let first = try await slot.acquire()
        let second = try await slot.acquire()
        XCTAssertEqual(first, "handle-1")
        XCTAssertEqual(second, "handle-1")

        // First holder releasing must keep the handle alive for the second holder.
        await slot.release()
        XCTAssertEqual(evicted.withLock { $0 }, [])

        // Final holder releasing evicts and closes the handle exactly once.
        await slot.release()
        XCTAssertEqual(evicted.withLock { $0 }, ["handle-1"])

        // Invalidating an unusable handle evicts it immediately and triggers a clean reload.
        let reloaded = try await slot.acquire()
        XCTAssertEqual(reloaded, "handle-2")
        await slot.invalidateCurrentIf { $0 == "handle-2" }
        XCTAssertEqual(evicted.withLock { $0 }, ["handle-1", "handle-2"])
        await slot.release()
        // Already evicted; releasing must not double-evict.
        XCTAssertEqual(evicted.withLock { $0 }, ["handle-1", "handle-2"])
    }

    private enum TestTimeoutError: Error {
        case timedOut
    }

    private actor BlockingLoaderGate {
        private var pendingValue: String?
        private var continuation: CheckedContinuation<String, Never>?

        func wait(onInstalled: @Sendable () -> Void = {}) async -> String {
            if let value = pendingValue {
                pendingValue = nil
                onInstalled()
                return value
            }
            return await withCheckedContinuation { continuation in
                self.continuation = continuation
                onInstalled()
            }
        }

        func release(_ value: String) {
            if let continuation {
                self.continuation = nil
                continuation.resume(returning: value)
            } else {
                pendingValue = value
            }
        }
    }

    func testCancellingSoleWaiterAbandonsHungLoadAndEvictsOrphanedResult() async throws {
        let evicted = OSAllocatedUnfairLock(initialState: [String]())
        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let (evictStream, evictCont) = AsyncStream<String>.makeStream()
        let hungGate = BlockingLoaderGate()
        let loads = CounterBox()

        let slot = MeetingSharedResourceSlot<String>(
            loader: {
                let attempt = loads.increment()
                if attempt == 1 {
                    return await hungGate.wait(onInstalled: { startedCont.yield() })
                }
                return "fresh-\(attempt)"
            },
            onEvict: { value in
                evicted.withLock { $0.append(value) }
                evictCont.yield(value)
            }
        )

        var startedIter = startedStream.makeAsyncIterator()
        let hungAcquire = Task { try await slot.acquire() }
        _ = await startedIter.next()

        hungAcquire.cancel()
        do {
            _ = try await hungAcquire.value
            XCTFail("Expected cancelled sole waiter to throw CancellationError")
        } catch is CancellationError {
            // Expected
        }

        let refsAfterCancel = await slot.currentRefCount
        XCTAssertEqual(refsAfterCancel, 0)

        // A new acquire must start a fresh load immediately instead of waiting on the abandoned attempt.
        let fresh = try await slot.acquire()
        XCTAssertEqual(fresh, "fresh-2")
        XCTAssertEqual(loads.value, 2)

        // Release the late orphaned loader and verify it evicts once without clobbering "fresh-2".
        await hungGate.release("stale-1")
        var evictIter = evictStream.makeAsyncIterator()
        let firstEvicted = await evictIter.next()
        XCTAssertEqual(firstEvicted, "stale-1")
        XCTAssertEqual(evicted.withLock { $0 }, ["stale-1"])

        let stillHasFresh = await slot.hasCachedValue
        XCTAssertTrue(stillHasFresh)

        await slot.release()
        XCTAssertEqual(evicted.withLock { $0 }, ["stale-1", "fresh-2"])
    }

    func testCancellingOneOfTwoWaitersLeavesOtherWaiterAndRefCountIntact() async throws {
        let evicted = OSAllocatedUnfairLock(initialState: [String]())
        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let gate = BlockingLoaderGate()
        let loads = CounterBox()

        let slot = MeetingSharedResourceSlot<String>(
            loader: {
                let attempt = loads.increment()
                let value = await gate.wait(onInstalled: { startedCont.yield() })
                return "\(value)-\(attempt)"
            },
            onEvict: { value in
                evicted.withLock { $0.append(value) }
            }
        )

        var startedIter = startedStream.makeAsyncIterator()
        let cancelledTask = Task { try await slot.acquire() }
        _ = await startedIter.next()

        let survivingTask = Task { try await slot.acquire() }
        while await slot.activeWaiterCount < 2 {
            await Task.yield()
        }

        cancelledTask.cancel()
        do {
            _ = try await cancelledTask.value
            XCTFail("Expected cancelled first waiter to throw CancellationError")
        } catch is CancellationError {
            // Expected
        }

        await gate.release("shared")

        let acquired = try await survivingTask.value
        XCTAssertEqual(acquired, "shared-1")
        XCTAssertEqual(loads.value, 1)

        let refsAfterSuccess = await slot.currentRefCount
        XCTAssertEqual(refsAfterSuccess, 1)
        XCTAssertEqual(evicted.withLock { $0 }, [])

        await slot.release()
        XCTAssertEqual(evicted.withLock { $0 }, ["shared-1"])
    }

    func testSharedLoadTimeoutResolvesAllWaitersAndAllowsImmediateRetry() async throws {
        let evicted = OSAllocatedUnfairLock(initialState: [String]())
        let (startedStream, startedCont) = AsyncStream<Void>.makeStream()
        let (evictStream, evictCont) = AsyncStream<String>.makeStream()
        let hungGate = BlockingLoaderGate()
        let loads = CounterBox()

        let slot = MeetingSharedResourceSlot<String>(
            loadTimeout: .milliseconds(50),
            timeoutError: { TestTimeoutError.timedOut },
            loader: {
                let attempt = loads.increment()
                if attempt == 1 {
                    return await hungGate.wait(onInstalled: { startedCont.yield() })
                }
                return "fresh-\(attempt)"
            },
            onEvict: { value in
                evicted.withLock { $0.append(value) }
                evictCont.yield(value)
            }
        )

        var startedIter = startedStream.makeAsyncIterator()
        let dictationAcquire = Task { try await slot.acquire() }
        let meetingAcquire = Task { try await slot.acquire() }
        _ = await startedIter.next()

        for task in [dictationAcquire, meetingAcquire] {
            do {
                _ = try await task.value
                XCTFail("Expected shared load timeout error")
            } catch is TestTimeoutError {
                // Expected
            }
        }

        let refsAfterTimeout = await slot.currentRefCount
        XCTAssertEqual(refsAfterTimeout, 0)
        let cachedAfterTimeout = await slot.hasCachedValue
        XCTAssertFalse(cachedAfterTimeout)

        let fresh = try await slot.acquire()
        XCTAssertEqual(fresh, "fresh-2")
        XCTAssertEqual(loads.value, 2)

        await hungGate.release("stale-1")
        var evictIter = evictStream.makeAsyncIterator()
        let orphanEvicted = await evictIter.next()
        XCTAssertEqual(orphanEvicted, "stale-1")

        await slot.release()
        XCTAssertEqual(evicted.withLock { $0 }, ["stale-1", "fresh-2"])
    }

    func testSharedLoadRetryFallsBackToCPUAndCapsInFlightHungLoads() async throws {
        let evicted = OSAllocatedUnfairLock(initialState: [String]())
        let preferGPUFlags = OSAllocatedUnfairLock(initialState: [Bool]())
        let (startedStream, startedCont) = AsyncStream<Int>.makeStream()
        let (evictStream, evictCont) = AsyncStream<String>.makeStream()
        let gate1 = BlockingLoaderGate()
        let gate2 = BlockingLoaderGate()
        let loads = CounterBox()

        let slot = MeetingSharedResourceSlot<String>(
            loadTimeout: .milliseconds(40),
            maxInFlightLoads: 2,
            timeoutError: { TestTimeoutError.timedOut },
            preferGPULoader: { preferGPU in
                preferGPUFlags.withLock { $0.append(preferGPU) }
                let attempt = loads.increment()
                switch attempt {
                case 1:
                    return await gate1.wait(onInstalled: { startedCont.yield(1) })
                case 2:
                    return await gate2.wait(onInstalled: { startedCont.yield(2) })
                default:
                    return "fresh-\(attempt)"
                }
            },
            onEvict: { value in
                evicted.withLock { $0.append(value) }
                evictCont.yield(value)
            }
        )

        var startedIter = startedStream.makeAsyncIterator()
        do {
            _ = try await slot.acquire()
            XCTFail("Expected attempt 1 to time out")
        } catch is TestTimeoutError {
            // Expected
        }
        _ = await startedIter.next()
        let inFlightAfterOne = await slot.activeInFlightLoadCount
        XCTAssertEqual(inFlightAfterOne, 1)

        // Retry while attempt 1 is still stuck skips GPU (`preferGPU == false`).
        do {
            _ = try await slot.acquire()
            XCTFail("Expected attempt 2 to time out")
        } catch is TestTimeoutError {
            // Expected
        }
        _ = await startedIter.next()
        let inFlightAfterTwo = await slot.activeInFlightLoadCount
        XCTAssertEqual(inFlightAfterTwo, 2)

        // Attempt 3 hits the concurrency cap without launching another hung loader.
        do {
            _ = try await slot.acquire()
            XCTFail("Expected attempt 3 to hit in-flight limit")
        } catch is MeetingSharedResourceLoadInFlightLimitError {
            // Expected
        }
        XCTAssertEqual(loads.value, 2)
        XCTAssertEqual(preferGPUFlags.withLock { $0 }, [true, false])

        // Once both abandoned loads finish and unwind, capacity and GPU preference recover.
        await gate1.release("stale-1")
        await gate2.release("stale-2")
        var evictIter = evictStream.makeAsyncIterator()
        let firstEvict = await evictIter.next()
        let secondEvict = await evictIter.next()
        XCTAssertNotNil(firstEvict)
        XCTAssertNotNil(secondEvict)
        XCTAssertEqual(Set(evicted.withLock { $0 }), ["stale-1", "stale-2"])

        let inFlightAfterUnwind = await slot.activeInFlightLoadCount
        XCTAssertEqual(inFlightAfterUnwind, 0)

        let recovered = try await slot.acquire()
        XCTAssertEqual(recovered, "fresh-3")
        XCTAssertEqual(preferGPUFlags.withLock { $0 }, [true, false, true])

        await slot.release()
    }
}
