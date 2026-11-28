import XCTest
@testable import Resonant

@MainActor
final class DeliveryReadinessTests: XCTestCase {
    func testAlreadyReadyReturnsWithoutMandatoryDelay() async {
        let started = ContinuousClock.now
        var reads = 0
        let ready = await DeliveryReadiness.wait(timeout: .seconds(10)) { reads += 1; return true }
        XCTAssertTrue(ready)
        XCTAssertEqual(reads, 1)
        XCTAssertLessThan(started.duration(to: .now), .seconds(1))
    }
    func testUnchangedFieldUsesFullBudgetWithBoundedReads() async {
        let started = ContinuousClock.now
        var reads = 0
        let ready = await DeliveryReadiness.wait(timeout: .milliseconds(40)) { reads += 1; return false }
        XCTAssertFalse(ready)
        XCTAssertLessThanOrEqual(reads, 4)
        XCTAssertGreaterThanOrEqual(reads, 2)
        XCTAssertGreaterThanOrEqual(started.duration(to: .now), .milliseconds(40))
    }

    func testSlowReadDoesNotCauseMoreOverdueReads() async {
        var reads = 0
        let ready = await DeliveryReadiness.wait(timeout: .milliseconds(5)) {
            reads += 1
            Thread.sleep(forTimeInterval: 0.02)
            return false
        }
        XCTAssertFalse(ready)
        XCTAssertEqual(reads, 1)
    }
}
