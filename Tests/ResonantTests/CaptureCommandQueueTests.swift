import XCTest
@testable import Resonant

@MainActor
final class CaptureCommandQueueTests: XCTestCase {
    func testStrictFIFOSerializationAcrossGenerations() async {
        let queue = CaptureCommandQueue()
        var events: [String] = []
        var startCount = 0
        var endCount = 0

        let start1Entered = expectation(description: "start-1 entered")
        let end1Entered = expectation(description: "end-1 entered")
        var start1Continuation: CheckedContinuation<Void, Never>?
        var end1Continuation: CheckedContinuation<Void, Never>?

        defer {
            start1Continuation?.resume()
            start1Continuation = nil
            end1Continuation?.resume()
            end1Continuation = nil
        }

        queue.onStart = { mode in
            startCount += 1
            let generation = startCount
            if generation == 1 {
                events.append("start-1:begin:\(mode.rawValue)")
                start1Entered.fulfill()
                await withCheckedContinuation { continuation in
                    start1Continuation = continuation
                }
                events.append("start-1:end")
            } else {
                events.append("start-\(generation):\(mode.rawValue)")
            }
        }
        queue.onEnd = { mode in
            endCount += 1
            let generation = endCount
            if generation == 1 {
                events.append("end-1:begin:\(mode.rawValue)")
                end1Entered.fulfill()
                await withCheckedContinuation { continuation in
                    end1Continuation = continuation
                }
                events.append("end-1:end")
            } else {
                events.append("end-\(generation):\(mode.rawValue)")
            }
        }

        queue.enqueue(.start(generation: 1, mode: .dictation, triggerUptime: 10.0))
        await fulfillment(of: [start1Entered], timeout: 2)

        XCTAssertTrue(queue.isExecutingStart)
        XCTAssertEqual(queue.executingGeneration, 1)
        XCTAssertTrue(queue.hasInFlightOrQueuedStart)
        XCTAssertFalse(queue.hasQueuedStart(for: 1))
        XCTAssertTrue(queue.hasPendingWork(for: 1))
        XCTAssertNotNil(queue.currentDrainTask)

        queue.enqueue(.end(generation: 1, mode: .dictation, stopUptime: 11.0, effectiveEndUptime: 11.0))
        queue.enqueue(.start(generation: 2, mode: .memo, triggerUptime: 12.0))
        await flushCallbacks()

        XCTAssertEqual(events, ["start-1:begin:dictation"])
        XCTAssertFalse(queue.hasQueuedStart(for: 1))
        XCTAssertTrue(queue.hasQueuedStart(for: 2))
        XCTAssertTrue(queue.hasPendingWork(for: 2))

        start1Continuation?.resume()
        start1Continuation = nil
        await fulfillment(of: [end1Entered], timeout: 2)

        XCTAssertEqual(events, ["start-1:begin:dictation", "start-1:end", "end-1:begin:dictation"])
        XCTAssertFalse(queue.isExecutingStart)
        XCTAssertEqual(queue.executingGeneration, 1)
        XCTAssertTrue(queue.hasInFlightOrQueuedStart)

        end1Continuation?.resume()
        end1Continuation = nil
        await queue.currentDrainTask?.value

        XCTAssertEqual(
            events,
            [
                "start-1:begin:dictation",
                "start-1:end",
                "end-1:begin:dictation",
                "end-1:end",
                "start-2:memo",
            ]
        )
        XCTAssertNil(queue.executingGeneration)
        XCTAssertFalse(queue.isExecutingStart)
        XCTAssertFalse(queue.hasInFlightOrQueuedStart)
        XCTAssertFalse(queue.hasPendingWork(for: 1))
        XCTAssertFalse(queue.hasPendingWork(for: 2))
        XCTAssertFalse(queue.hasQueuedStart(for: 2))
        XCTAssertNil(queue.currentDrainTask)
    }

    func testTerminalStopPurgesQueuedLockAndIgnoresSubsequentLockOrDuplicateEnd() async {
        let queue = CaptureCommandQueue()
        var events: [String] = []
        var completedGenerations: [UInt64] = []

        let startEntered = expectation(description: "start-1 entered")
        var startContinuation: CheckedContinuation<Void, Never>?
        defer {
            startContinuation?.resume()
            startContinuation = nil
        }

        queue.onStart = { mode in
            events.append("start:\(mode.rawValue)")
            startEntered.fulfill()
            await withCheckedContinuation { continuation in
                startContinuation = continuation
            }
        }
        queue.onLock = {
            events.append("lock")
        }
        queue.onPromoteToMemo = {
            events.append("promote")
            return true
        }
        queue.onEnd = { mode in
            events.append("end:\(mode.rawValue)")
        }
        queue.onStartCompleted = { generation in
            completedGenerations.append(generation)
        }

        queue.enqueue(.start(generation: 1, mode: .dictation, triggerUptime: 10.0))
        await fulfillment(of: [startEntered], timeout: 2)

        queue.enqueue(.lock(generation: 1))
        queue.enqueue(.end(generation: 1, mode: .dictation, stopUptime: 11.0, effectiveEndUptime: nil))
        queue.enqueue(.lock(generation: 1))
        queue.enqueue(.promoteToMemo(generation: 1))
        queue.enqueue(.end(generation: 1, mode: .dictation, stopUptime: 12.0, effectiveEndUptime: 11.5))

        startContinuation?.resume()
        startContinuation = nil
        await queue.currentDrainTask?.value

        XCTAssertEqual(events, ["start:dictation", "end:dictation"])
        XCTAssertTrue(completedGenerations.isEmpty)
    }

    func testQueuedPromoteToMemoBeforeTerminalStopStillRunsBeforeEnd() async {
        let queue = CaptureCommandQueue()
        var events: [String] = []
        let startEntered = expectation(description: "start entered")
        var startContinuation: CheckedContinuation<Void, Never>?
        defer {
            startContinuation?.resume()
            startContinuation = nil
        }

        var promoteResult = true
        queue.onStart = { mode in
            events.append("start:\(mode.rawValue)")
            if mode == .dictation {
                startEntered.fulfill()
                await withCheckedContinuation { continuation in
                    startContinuation = continuation
                }
            }
        }
        queue.onPromoteToMemo = {
            events.append("promote:\(promoteResult)")
            return promoteResult
        }
        queue.onEnd = { mode in
            events.append("end:\(mode.rawValue)")
        }

        // Case 1: promote succeeds before queued end(.memo)
        queue.enqueue(.start(generation: 1, mode: .dictation, triggerUptime: 10.0))
        await fulfillment(of: [startEntered], timeout: 2)
        queue.enqueue(.promoteToMemo(generation: 1))
        queue.enqueue(.end(generation: 1, mode: .memo, stopUptime: 11.0, effectiveEndUptime: nil))
        startContinuation?.resume()
        startContinuation = nil
        await queue.currentDrainTask?.value

        XCTAssertEqual(events, ["start:dictation", "promote:true", "end:memo"])

        // Case 2: promote returns false when stop is already queued -> fallback start(.memo) must NOT run
        events.removeAll()
        promoteResult = false
        let start2Entered = expectation(description: "start-2 entered")
        queue.onStart = { mode in
            events.append("start:\(mode.rawValue)")
            if mode == .dictation {
                start2Entered.fulfill()
                await withCheckedContinuation { continuation in
                    startContinuation = continuation
                }
            }
        }

        queue.enqueue(.start(generation: 2, mode: .dictation, triggerUptime: 20.0))
        await fulfillment(of: [start2Entered], timeout: 2)
        queue.enqueue(.promoteToMemo(generation: 2))
        queue.enqueue(.end(generation: 2, mode: .memo, stopUptime: 21.0, effectiveEndUptime: nil))
        startContinuation?.resume()
        startContinuation = nil
        await queue.currentDrainTask?.value

        XCTAssertEqual(events, ["start:dictation", "promote:false", "end:memo"])
    }

    func testMarkRejectedPurgesQueuedCommandsForGenerationWhilePreservingNextGeneration() async {
        let queue = CaptureCommandQueue()
        var events: [String] = []
        var completedGenerations: [UInt64] = []
        var startCount = 0

        let start1Entered = expectation(description: "start-1 entered")
        var start1Continuation: CheckedContinuation<Void, Never>?
        defer {
            start1Continuation?.resume()
            start1Continuation = nil
        }

        queue.onStart = { mode in
            startCount += 1
            let generation = startCount
            events.append("start-\(generation):\(mode.rawValue)")
            if generation == 1 {
                start1Entered.fulfill()
                await withCheckedContinuation { continuation in
                    start1Continuation = continuation
                }
            }
        }
        queue.onPromoteToMemo = {
            events.append("promote")
            return true
        }
        queue.onLock = {
            events.append("lock")
        }
        queue.onEnd = { mode in
            events.append("end:\(mode.rawValue)")
        }
        queue.onStartCompleted = { generation in
            completedGenerations.append(generation)
        }

        queue.enqueue(.start(generation: 1, mode: .dictation, triggerUptime: 10.0))
        await fulfillment(of: [start1Entered], timeout: 2)

        queue.enqueue(.promoteToMemo(generation: 1))
        queue.enqueue(.lock(generation: 1))
        queue.enqueue(.end(generation: 1, mode: .dictation, stopUptime: 11.0, effectiveEndUptime: nil))
        queue.enqueue(.start(generation: 2, mode: .dictation, triggerUptime: 12.0))

        queue.markRejected(generation: 1)

        // Late commands for the rejected generation must also be ignored.
        queue.enqueue(.promoteToMemo(generation: 1))
        queue.enqueue(.lock(generation: 1))
        queue.enqueue(.end(generation: 1, mode: .dictation, stopUptime: 13.0, effectiveEndUptime: nil))

        XCTAssertTrue(queue.hasPendingWork(for: 2))

        start1Continuation?.resume()
        start1Continuation = nil
        await queue.currentDrainTask?.value

        XCTAssertEqual(events, ["start-1:dictation", "start-2:dictation"])
        XCTAssertEqual(completedGenerations, [2])
        XCTAssertFalse(queue.hasPendingWork(for: 1))
        XCTAssertFalse(queue.hasPendingWork(for: 2))
    }

    func testTypedUptimeConsumption() async throws {
        let queue = CaptureCommandQueue()

        XCTAssertNil(queue.consumeStartUptime())
        XCTAssertNil(queue.consumeStopUptime())
        XCTAssertNil(queue.consumeEffectiveEndUptime())

        queue.setPreparedStartUptime(42.5)
        XCTAssertEqual(try XCTUnwrap(queue.consumeStartUptime()), 42.5, accuracy: 1e-6)
        XCTAssertNil(queue.consumeStartUptime())

        var consumedStartInCallback: TimeInterval?
        var consumedStopInCallback: TimeInterval?
        var consumedEffectiveEndInCallback: TimeInterval?

        queue.onStart = { _ in
            consumedStartInCallback = queue.consumeStartUptime()
            XCTAssertNil(queue.consumeStartUptime())
        }
        queue.onEnd = { _ in
            consumedStopInCallback = queue.consumeStopUptime()
            consumedEffectiveEndInCallback = queue.consumeEffectiveEndUptime()
            XCTAssertNil(queue.consumeStopUptime())
            XCTAssertNil(queue.consumeEffectiveEndUptime())
        }

        queue.setPreparedStartUptime(49.0)
        queue.enqueue(.start(generation: 1, mode: .dictation, triggerUptime: 50.0))
        queue.enqueue(.end(generation: 1, mode: .dictation, stopUptime: 60.0, effectiveEndUptime: 59.25))
        await queue.currentDrainTask?.value

        XCTAssertEqual(try XCTUnwrap(consumedStartInCallback), 50.0, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(consumedStopInCallback), 60.0, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(consumedEffectiveEndInCallback), 59.25, accuracy: 1e-6)
        XCTAssertNil(queue.consumeStartUptime())

        // Unconsumed active start uptime is cleared when .start finishes, while
        // unconsumed end uptimes remain available until consumed or cleared by consumeStartUptime().
        queue.onStart = { _ in }
        queue.onEnd = { _ in }
        queue.enqueue(.start(generation: 2, mode: .memo, triggerUptime: 70.0))
        queue.enqueue(.end(generation: 2, mode: .memo, stopUptime: 75.0, effectiveEndUptime: 74.5))
        await queue.currentDrainTask?.value

        XCTAssertEqual(try XCTUnwrap(queue.consumeStopUptime()), 75.0, accuracy: 1e-6)
        XCTAssertEqual(try XCTUnwrap(queue.consumeEffectiveEndUptime()), 74.5, accuracy: 1e-6)
        XCTAssertNil(queue.consumeStartUptime())
        XCTAssertNil(queue.consumeStopUptime())
        XCTAssertNil(queue.consumeEffectiveEndUptime())

        queue.enqueue(.end(generation: 3, mode: .memo, stopUptime: 80.0, effectiveEndUptime: 79.5))
        await queue.currentDrainTask?.value
        XCTAssertNil(queue.consumeStartUptime())
        XCTAssertNil(queue.consumeStopUptime())
        XCTAssertNil(queue.consumeEffectiveEndUptime())
    }

    func testWaitUntilStartFinishesSuspendsUntilCompletionOrRejection() async {
        let queue = CaptureCommandQueue()

        // Returns immediately when no start is pending or executing.
        await queue.waitUntilStartFinishes(generation: 99)

        let start1Entered = expectation(description: "start-1 entered")
        var start1Continuation: CheckedContinuation<Void, Never>?
        var start2Continuation: CheckedContinuation<Void, Never>?
        defer {
            start1Continuation?.resume()
            start1Continuation = nil
            start2Continuation?.resume()
            start2Continuation = nil
        }

        var startCount = 0
        let start2Entered = expectation(description: "start-2 entered")
        queue.onStart = { _ in
            startCount += 1
            if startCount == 1 {
                start1Entered.fulfill()
                await withCheckedContinuation { continuation in
                    start1Continuation = continuation
                }
            } else {
                start2Entered.fulfill()
                await withCheckedContinuation { continuation in
                    start2Continuation = continuation
                }
            }
        }

        queue.enqueue(.start(generation: 1, mode: .dictation, triggerUptime: 10.0))
        await fulfillment(of: [start1Entered], timeout: 2)

        var waiter1Finished = false
        let waiter1Task = Task { @MainActor in
            await queue.waitUntilStartFinishes(generation: 1)
            waiter1Finished = true
        }
        await flushCallbacks()
        XCTAssertFalse(waiter1Finished)

        start1Continuation?.resume()
        start1Continuation = nil
        await waiter1Task.value
        XCTAssertTrue(waiter1Finished)

        // Calling waitUntilStartFinishes after completion returns immediately.
        await queue.waitUntilStartFinishes(generation: 1)

        // Rejection wakes waiter immediately even before onStart returns.
        queue.enqueue(.start(generation: 2, mode: .dictation, triggerUptime: 20.0))
        await fulfillment(of: [start2Entered], timeout: 2)

        var waiter2Finished = false
        let waiter2Task = Task { @MainActor in
            await queue.waitUntilStartFinishes(generation: 2)
            waiter2Finished = true
        }
        await flushCallbacks()
        XCTAssertFalse(waiter2Finished)

        queue.markRejected(generation: 2)
        await waiter2Task.value
        XCTAssertTrue(waiter2Finished)

        // Calling waitUntilStartFinishes on already-rejected generation returns immediately.
        await queue.waitUntilStartFinishes(generation: 2)

        start2Continuation?.resume()
        start2Continuation = nil
        await queue.currentDrainTask?.value
    }

    func testWaitUntilStartFinishesHandlesWaiterCancellationCleanly() async {
        let queue = CaptureCommandQueue()
        let startEntered = expectation(description: "start entered")
        var startContinuation: CheckedContinuation<Void, Never>?
        defer {
            startContinuation?.resume()
            startContinuation = nil
        }

        queue.onStart = { _ in
            startEntered.fulfill()
            await withCheckedContinuation { continuation in
                startContinuation = continuation
            }
        }

        queue.enqueue(.start(generation: 1, mode: .dictation, triggerUptime: 10.0))
        await fulfillment(of: [startEntered], timeout: 2)

        let cancelledWaiter = Task { @MainActor in
            await queue.waitUntilStartFinishes(generation: 1)
        }
        await flushCallbacks()
        cancelledWaiter.cancel()
        await cancelledWaiter.value

        startContinuation?.resume()
        startContinuation = nil
        await queue.currentDrainTask?.value
    }

    func testCancelAllPendingClearsQueueWakesWaitersAndAllowsSubsequentGeneration() async {
        let queue = CaptureCommandQueue()
        var events: [String] = []
        var completedGenerations: [UInt64] = []
        var startCount = 0

        let start1Entered = expectation(description: "start-1 entered")
        var start1Continuation: CheckedContinuation<Void, Never>?
        defer {
            start1Continuation?.resume()
            start1Continuation = nil
        }

        queue.onStart = { mode in
            startCount += 1
            let generation = startCount
            events.append("start-\(generation):\(mode.rawValue)")
            if generation == 1 {
                start1Entered.fulfill()
                await withCheckedContinuation { continuation in
                    start1Continuation = continuation
                }
            }
        }
        queue.onPromoteToMemo = {
            events.append("promote")
            return true
        }
        queue.onLock = {
            events.append("lock")
        }
        queue.onEnd = { mode in
            events.append("end:\(mode.rawValue)")
        }
        queue.onStartCompleted = { generation in
            completedGenerations.append(generation)
        }

        queue.setPreparedStartUptime(15.0)
        queue.enqueue(.start(generation: 1, mode: .dictation, triggerUptime: 16.0))
        await fulfillment(of: [start1Entered], timeout: 2)
        let gen1DrainTask = queue.currentDrainTask
        XCTAssertNotNil(gen1DrainTask)

        queue.enqueue(.promoteToMemo(generation: 1))
        queue.enqueue(.lock(generation: 1))
        queue.enqueue(.end(generation: 1, mode: .dictation, stopUptime: 17.0, effectiveEndUptime: 17.0))
        queue.enqueue(.start(generation: 2, mode: .dictation, triggerUptime: 18.0))

        var waiter1Finished = false
        var waiter2Finished = false
        let waiter1 = Task { @MainActor in
            await queue.waitUntilStartFinishes(generation: 1)
            waiter1Finished = true
        }
        let waiter2 = Task { @MainActor in
            await queue.waitUntilStartFinishes(generation: 2)
            waiter2Finished = true
        }
        await flushCallbacks()
        XCTAssertFalse(waiter1Finished)
        XCTAssertFalse(waiter2Finished)

        queue.cancelAllPending()
        await waiter1.value
        await waiter2.value

        XCTAssertTrue(waiter1Finished)
        XCTAssertTrue(waiter2Finished)
        XCTAssertNil(queue.currentDrainTask)
        XCTAssertEqual(queue.cancelledInFlightStartMode, .dictation)
        XCTAssertNil(queue.consumeStartUptime())
        XCTAssertNil(queue.consumeStopUptime())
        XCTAssertNil(queue.consumeEffectiveEndUptime())
        XCTAssertFalse(queue.hasPendingWork(for: 2))

        // Enqueuing a new generation while the cancelled start is still unwinding must still drain cleanly.
        queue.enqueue(.start(generation: 3, mode: .memo, triggerUptime: 25.0))
        let gen3DrainTask = queue.currentDrainTask
        XCTAssertNotNil(gen3DrainTask)
        start1Continuation?.resume()
        start1Continuation = nil
        await gen1DrainTask?.value
        await gen3DrainTask?.value

        XCTAssertEqual(events, ["start-1:dictation", "start-2:memo"])
        XCTAssertEqual(completedGenerations, [3])
        XCTAssertNil(queue.cancelledInFlightStartMode)
        XCTAssertNil(queue.currentDrainTask)
    }

    func testCancelAllPendingCancelsSuspendedStartTaskAndClearsDrainTaskImmediately() async {
        let queue = CaptureCommandQueue()
        var events: [String] = []
        var completedGenerations: [UInt64] = []
        var startCount = 0

        let start1Entered = expectation(description: "start-1 entered")
        let start1CancelledExpectation = expectation(description: "start-1 cancelled")
        let start2Completed = expectation(description: "start-2 completed")
        let start1Gate = QueueTestCancellationBox()
        start1Gate.onEntered = { start1Entered.fulfill() }
        start1Gate.onCancel = { start1CancelledExpectation.fulfill() }
        defer { start1Gate.resume() }

        queue.onStart = { mode in
            startCount += 1
            let generation = startCount
            events.append("start-\(generation):\(mode.rawValue)")
            if generation == 1 {
                await start1Gate.suspend()
            } else {
                start2Completed.fulfill()
            }
        }
        queue.onStartCompleted = { generation in
            completedGenerations.append(generation)
        }

        queue.enqueue(.start(generation: 1, mode: .dictation, triggerUptime: 10.0))
        await fulfillment(of: [start1Entered], timeout: 2)
        XCTAssertEqual(queue.executingGeneration, 1)
        let gen1DrainTask = queue.currentDrainTask
        XCTAssertNotNil(gen1DrainTask)

        queue.cancelAllPending()
        XCTAssertNil(queue.currentDrainTask)
        XCTAssertNil(queue.executingGeneration)
        XCTAssertEqual(queue.cancelledInFlightStartMode, .dictation)

        // Subsequent start drains immediately without waiting on the cancelled start.
        queue.enqueue(.start(generation: 2, mode: .memo, triggerUptime: 12.0))
        let gen2DrainTask = queue.currentDrainTask
        XCTAssertNotNil(gen2DrainTask)
        await fulfillment(of: [start1CancelledExpectation, start2Completed], timeout: 2)
        await gen1DrainTask?.value
        await gen2DrainTask?.value

        XCTAssertTrue(start1Gate.wasCancelled)
        XCTAssertEqual(events, ["start-1:dictation", "start-2:memo"])
        XCTAssertEqual(completedGenerations, [2])
        XCTAssertNil(queue.cancelledInFlightStartMode)
        XCTAssertNil(queue.currentDrainTask)
    }

    func testWaitUntilPriorWorkFinishesSuspendsUntilPriorEndCompletesAndHandlesCancellation() async {
        let queue = CaptureCommandQueue()

        // Returns immediately when no prior work exists.
        XCTAssertFalse(queue.hasPendingWorkBefore(generation: 1))
        await queue.waitUntilPriorWorkFinishes(before: 1)

        let end1Entered = expectation(description: "end-1 entered")
        var end1Continuation: CheckedContinuation<Void, Never>?
        defer {
            end1Continuation?.resume()
            end1Continuation = nil
        }

        queue.onEnd = { _ in
            await withCheckedContinuation { continuation in
                end1Continuation = continuation
                end1Entered.fulfill()
            }
        }

        queue.enqueue(.end(generation: 1, mode: .dictation, stopUptime: 10.0, effectiveEndUptime: nil))
        await fulfillment(of: [end1Entered], timeout: 2)

        XCTAssertFalse(queue.hasPendingWorkBefore(generation: 1))
        XCTAssertTrue(queue.hasPendingWorkBefore(generation: 2))

        // Waiter for generation <= executingGeneration returns immediately.
        await queue.waitUntilPriorWorkFinishes(before: 1)

        var waiter2Finished = false
        let waiter2 = Task { @MainActor in
            await queue.waitUntilPriorWorkFinishes(before: 2)
            waiter2Finished = true
        }
        let cancelledWaiter = Task { @MainActor in
            await queue.waitUntilPriorWorkFinishes(before: 2)
        }
        await flushCallbacks()
        XCTAssertFalse(waiter2Finished)

        cancelledWaiter.cancel()
        await cancelledWaiter.value
        XCTAssertFalse(waiter2Finished)

        end1Continuation?.resume()
        end1Continuation = nil
        await waiter2.value
        XCTAssertTrue(waiter2Finished)
        XCTAssertFalse(queue.hasPendingWorkBefore(generation: 2))
        await queue.currentDrainTask?.value

        // Rejecting queued prior-generation work also wakes waiters.
        let start2Entered = expectation(description: "start-2 entered")
        var start2Continuation: CheckedContinuation<Void, Never>?
        defer {
            start2Continuation?.resume()
            start2Continuation = nil
        }
        queue.onStart = { _ in
            await withCheckedContinuation { continuation in
                start2Continuation = continuation
                start2Entered.fulfill()
            }
        }
        queue.enqueue(.start(generation: 2, mode: .dictation, triggerUptime: 20.0))
        let start2DrainTask = queue.currentDrainTask
        XCTAssertNotNil(start2DrainTask)
        await fulfillment(of: [start2Entered], timeout: 2)

        var waiter3Finished = false
        let waiter3 = Task { @MainActor in
            await queue.waitUntilPriorWorkFinishes(before: 3)
            waiter3Finished = true
        }
        await flushCallbacks()
        XCTAssertFalse(waiter3Finished)

        queue.cancelAllPending()
        await waiter3.value
        XCTAssertTrue(waiter3Finished)

        start2Continuation?.resume()
        start2Continuation = nil
        await start2DrainTask?.value
    }

    func testConsecutiveQueuedCommandsDrainInSingleDrainTaskFIFO() async throws {
        let queue = CaptureCommandQueue()
        var events: [String] = []
        var completedGenerations: [UInt64] = []

        queue.onStart = { mode in
            events.append("start:\(mode.rawValue)")
        }
        queue.onPromoteToMemo = {
            events.append("promote")
            return true
        }
        queue.onLock = {
            events.append("lock")
        }
        queue.onEnd = { mode in
            events.append("end:\(mode.rawValue)")
        }
        queue.onStartCompleted = { generation in
            completedGenerations.append(generation)
        }

        queue.enqueue(.start(generation: 1, mode: .dictation, triggerUptime: 1.0))
        let drainTask = try XCTUnwrap(queue.currentDrainTask)
        queue.enqueue(.promoteToMemo(generation: 1))
        queue.enqueue(.lock(generation: 1))
        queue.enqueue(.start(generation: 70, mode: .dictation, triggerUptime: 2.0))
        queue.enqueue(.end(generation: 70, mode: .dictation, stopUptime: 3.0, effectiveEndUptime: nil))

        XCTAssertEqual(queue.currentDrainTask, drainTask)
        await drainTask.value

        XCTAssertEqual(
            events,
            ["start:dictation", "promote", "lock", "start:dictation", "end:dictation"]
        )
        XCTAssertEqual(completedGenerations, [1])
        XCTAssertNil(queue.currentDrainTask)
    }

    func testTaskLocalCommandContextTracksOriginatingGenerationAcrossCancelledDrainUnwind() async throws {
        let queue = CaptureCommandQueue()
        var startCount = 0

        let start1Entered = expectation(description: "start-1 entered")
        let start2Entered = expectation(description: "start-2 entered")
        var start1Continuation: CheckedContinuation<Void, Never>?
        var start2Continuation: CheckedContinuation<Void, Never>?
        defer {
            start1Continuation?.resume()
            start1Continuation = nil
            start2Continuation?.resume()
            start2Continuation = nil
        }

        var gen1DirectContext: CaptureTaskCommandContext?
        var gen1UnstructuredContextDuringUnwind: CaptureTaskCommandContext?
        var gen1CancelledModeDuringUnwind: DictationMode?
        var gen2DirectContext: CaptureTaskCommandContext?
        var gen2CancelledModeDuringStart: DictationMode?
        var queueExecutingGenerationDuringGen1Unwind: UInt64?

        queue.onStart = { _ in
            startCount += 1
            let index = startCount
            if index == 1 {
                gen1DirectContext = queue.currentTaskCommand
                await withCheckedContinuation { continuation in
                    start1Continuation = continuation
                    start1Entered.fulfill()
                }
                queueExecutingGenerationDuringGen1Unwind = queue.executingGeneration
                if let context = queue.currentTaskCommand {
                    gen1CancelledModeDuringUnwind = queue.cancelledInFlightStartMode(for: context.drainID)
                }
                // Unstructured Task.init inherits @TaskLocal context across executor hops.
                let nestedTask = Task { @MainActor in
                    gen1UnstructuredContextDuringUnwind = queue.currentTaskCommand
                }
                await nestedTask.value
            } else {
                gen2DirectContext = queue.currentTaskCommand
                if let context = queue.currentTaskCommand {
                    gen2CancelledModeDuringStart = queue.cancelledInFlightStartMode(for: context.drainID)
                }
                await withCheckedContinuation { continuation in
                    start2Continuation = continuation
                    start2Entered.fulfill()
                }
            }
        }

        XCTAssertNil(queue.currentTaskCommand)

        queue.enqueue(.start(generation: 1, mode: .dictation, triggerUptime: 10.0))
        let drain1 = try XCTUnwrap(queue.currentDrainTask)
        await fulfillment(of: [start1Entered], timeout: 2)
        let capturedGen1Context = try XCTUnwrap(gen1DirectContext)
        XCTAssertEqual(capturedGen1Context.generation, 1)
        XCTAssertTrue(capturedGen1Context.isStart)

        queue.cancelAllPending()

        queue.enqueue(.start(generation: 2, mode: .memo, triggerUptime: 12.0))
        let drain2 = try XCTUnwrap(queue.currentDrainTask)
        await fulfillment(of: [start2Entered], timeout: 2)
        let capturedGen2Context = try XCTUnwrap(gen2DirectContext)
        XCTAssertEqual(capturedGen2Context.generation, 2)
        XCTAssertTrue(capturedGen2Context.isStart)
        XCTAssertNotEqual(capturedGen2Context.drainID, capturedGen1Context.drainID)
        XCTAssertNil(gen2CancelledModeDuringStart)
        XCTAssertEqual(queue.cancelledInFlightStartMode(for: capturedGen1Context.drainID), .dictation)

        // Resume gen 1 while gen 2 is still executing so both drains overlap.
        start1Continuation?.resume()
        start1Continuation = nil
        await drain1.value

        XCTAssertEqual(queueExecutingGenerationDuringGen1Unwind, 2)
        XCTAssertEqual(gen1CancelledModeDuringUnwind, .dictation)
        XCTAssertEqual(gen1UnstructuredContextDuringUnwind, capturedGen1Context)

        start2Continuation?.resume()
        start2Continuation = nil
        await drain2.value

        XCTAssertNil(queue.currentTaskCommand)
        XCTAssertNil(queue.currentDrainTask)
    }

    func testCancelAllPendingDuringPromoteFallbackMemoStartTracksCancelledInFlightStartMode() async throws {
        let queue = CaptureCommandQueue()
        var events: [String] = []
        var startedModes: [DictationMode] = []

        let fallbackEntered = expectation(description: "fallback memo start entered")
        var fallbackContinuation: CheckedContinuation<Void, Never>?
        defer {
            fallbackContinuation?.resume()
            fallbackContinuation = nil
        }

        var capturedContextDuringFallback: CaptureTaskCommandContext?
        var contextDuringUnwind: CaptureTaskCommandContext?
        var cancelledModeDuringUnwind: DictationMode?

        queue.onPromoteToMemo = {
            events.append("promote:false")
            return false
        }
        queue.onStart = { mode in
            startedModes.append(mode)
            events.append("start:\(mode.rawValue)")
            capturedContextDuringFallback = queue.currentTaskCommand
            await withCheckedContinuation { continuation in
                fallbackContinuation = continuation
                fallbackEntered.fulfill()
            }
            contextDuringUnwind = queue.currentTaskCommand
            if let context = queue.currentTaskCommand {
                cancelledModeDuringUnwind = queue.cancelledInFlightStartMode(for: context.drainID)
            }
        }

        queue.enqueue(.promoteToMemo(generation: 1))
        let drain1 = try XCTUnwrap(queue.currentDrainTask)
        await fulfillment(of: [fallbackEntered], timeout: 2)

        let capturedContext = try XCTUnwrap(capturedContextDuringFallback)
        XCTAssertEqual(capturedContext.generation, 1)
        XCTAssertTrue(capturedContext.isStart)
        XCTAssertTrue(queue.isExecutingStart)
        XCTAssertEqual(queue.executingGeneration, 1)

        queue.cancelAllPending()
        XCTAssertNil(queue.currentDrainTask)
        XCTAssertNil(queue.executingGeneration)
        XCTAssertEqual(queue.cancelledInFlightStartMode, .memo)
        XCTAssertEqual(queue.cancelledInFlightStartMode(for: capturedContext.drainID), .memo)

        fallbackContinuation?.resume()
        fallbackContinuation = nil
        await drain1.value

        XCTAssertEqual(startedModes, [.memo])
        XCTAssertEqual(events, ["promote:false", "start:memo"])
        XCTAssertEqual(contextDuringUnwind, capturedContext)
        XCTAssertEqual(cancelledModeDuringUnwind, .memo)
        XCTAssertNil(queue.cancelledInFlightStartMode)
        XCTAssertNil(queue.currentDrainTask)
    }

    private func flushCallbacks() async {
        for _ in 0..<4 {
            await Task.yield()
        }
    }
}

@MainActor
private final class QueueTestCancellationBox {
    var onEntered: (() -> Void)?
    var onCancel: (() -> Void)?
    private var continuation: CheckedContinuation<Void, Never>?
    private(set) var wasCancelled = false

    func suspend() async {
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    self.wasCancelled = true
                    let callback = self.onCancel
                    self.onCancel = nil
                    self.onEntered = nil
                    callback?()
                    continuation.resume()
                    return
                }
                self.continuation = continuation
                let entered = self.onEntered
                self.onEntered = nil
                entered?()
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancel()
            }
        }
    }

    func resume() {
        onCancel = nil
        onEntered = nil
        guard let continuation else { return }
        self.continuation = nil
        continuation.resume()
    }

    private func cancel() {
        wasCancelled = true
        let callback = onCancel
        onCancel = nil
        onEntered = nil
        callback?()
        resume()
    }
}
