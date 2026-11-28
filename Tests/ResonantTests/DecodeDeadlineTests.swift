import XCTest
@testable import Resonant

final class DecodeDeadlineTests: XCTestCase {
    func testReturnsResultWhenOperationBeatsDeadline() async throws {
        let value = try await DecodeDeadline.run(timeout: .seconds(5)) { 42 }
        XCTAssertEqual(value, 42)
    }

    func testPropagatesOperationError() async {
        do {
            _ = try await DecodeDeadline.run(timeout: .seconds(5)) { () async throws -> Int in
                throw DictationError.transcriptionFailed
            }
            XCTFail("Expected the operation error")
        } catch DictationError.transcriptionFailed {
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testTimesOutWithoutWaitingForNonCooperativeOperation() async {
        let release = DispatchSemaphore(value: 0)
        defer { release.signal() }
        let invalidated = expectation(description: "Decoder invalidated before timeout returns")
        let started = ContinuousClock.now
        do {
            // Ignores cancellation, like a wedged CoreML prediction.
            _ = try await DecodeDeadline.run(timeout: .milliseconds(50), onTimeout: { invalidated.fulfill() }) { () async throws -> Int in
                await withCheckedContinuation { continuation in
                    DispatchQueue.global().async {
                        release.wait()
                        continuation.resume()
                    }
                }
                return 1
            }
            XCTFail("Expected a timeout")
        } catch DictationError.transcriptionTimedOut {
            XCTAssertLessThan(ContinuousClock.now - started, .seconds(5))
            await fulfillment(of: [invalidated], timeout: 1)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testBudgetScalesWithClipLengthAboveFloor() {
        XCTAssertEqual(DecodeDeadline.budget(forAudioDuration: 2), .seconds(30))
        XCTAssertEqual(DecodeDeadline.budget(forAudioDuration: 60), .seconds(180))
    }
}
