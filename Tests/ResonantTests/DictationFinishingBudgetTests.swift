import XCTest
@testable import Resonant

@MainActor
final class DictationFinishingBudgetTests: XCTestCase {
    func testSecondStageSharesRemainingBudget() async {
        // Each stage alone fits the budget; together they don't. Margins of
        // ~400 ms on both sides keep slow CI runners from flipping either
        // outcome.
        let budget = DictationFinishingBudget(duration: .seconds(1))
        let first = await budget.value {
            try? await Task.sleep(for: .milliseconds(600))
            return "clean"
        }
        let second = await budget.value {
            try? await Task.sleep(for: .milliseconds(600))
            return "repair"
        }
        XCTAssertEqual(first, "clean")
        XCTAssertNil(second)
    }

    func testDeadlineDoesNotWaitForUncooperativeProvider() async {
        let gate = BudgetTestGate()
        let budget = DictationFinishingBudget(duration: .milliseconds(20))
        let result = await budget.value {
            await gate.wait()
            return "late"
        }
        XCTAssertNil(result)
        await gate.open()
    }

    func testCancellationDoesNotWaitForProviderOrDeadline() async {
        let gate = BudgetTestGate()
        let task = Task {
            await DictationFinishingBudget(duration: .seconds(60)).value {
                await gate.wait()
                return "late"
            }
        }
        await Task.yield()
        task.cancel()
        let result = await task.value
        XCTAssertNil(result)
        await gate.open()
    }
}

private actor BudgetTestGate {
    private var isOpen = false
    private var waiter: CheckedContinuation<Void, Never>?
    func wait() async { if !isOpen { await withCheckedContinuation { waiter = $0 } } }
    func open() { isOpen = true; waiter?.resume(); waiter = nil }
}
