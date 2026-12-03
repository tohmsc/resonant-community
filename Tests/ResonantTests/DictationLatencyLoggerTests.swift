import XCTest
@testable import Resonant

@MainActor
final class DictationLatencyLoggerTests: XCTestCase {

    func testFinishMeasuresThroughTerminalFailureAfterLastStageMark() {
        var now = ContinuousClock.now
        let logger = DictationLatencyLogger(targetBundleId: nil, now: { now })

        now = now.advanced(by: .milliseconds(120))
        logger.mark("txStart")
        now = now.advanced(by: .milliseconds(80))
        logger.mark("txEnd")
        now = now.advanced(by: .milliseconds(650))

        let event = logger.finish(outcome: "failure")

        XCTAssertEqual(event.transcriptionMs, 80)
        XCTAssertEqual(event.totalMs, 850)
        XCTAssertEqual(event.outcome, "failure")
    }

    func testPasteDispatchIsMeasuredToTheLastInputThatReachedTheTarget() {
        var now = ContinuousClock.now
        let logger = DictationLatencyLogger(targetBundleId: nil, now: { now })

        logger.mark("pasteStart")
        now = now.advanced(by: .milliseconds(10))
        logger.mark("pasteDispatched") // AX write the target went on to ignore
        now = now.advanced(by: .milliseconds(100))
        logger.mark("pasteDispatched") // the ⌘V that delivered
        now = now.advanced(by: .milliseconds(350))
        logger.mark("pasteEnd")

        let event = logger.finish()

        XCTAssertEqual(event.pasteDispatchMs, 110)
        XCTAssertEqual(event.pasteMs, 460)
    }

    func testPasteDispatchIsAbsentWhenNothingWasDispatched() {
        let logger = DictationLatencyLogger(targetBundleId: nil)
        logger.mark("pasteStart")
        logger.mark("pasteEnd")
        XCTAssertNil(logger.finish(outcome: "failure").pasteDispatchMs)
    }

    func testFinishIsIdempotentAndKeepsFirstTerminalOutcome() {
        var now = ContinuousClock.now
        let logger = DictationLatencyLogger(targetBundleId: nil, now: { now })
        now = now.advanced(by: .milliseconds(40))
        let first = logger.finish(outcome: "cancelled")
        now = now.advanced(by: .seconds(1))
        let second = logger.finish(outcome: "success")

        XCTAssertEqual(first, second)
        XCTAssertEqual(second.totalMs, 40)
        XCTAssertEqual(second.outcome, "cancelled")
    }

    func testFormattedSummaryIncludesStartPathAndStreamingFields() {
        var now = ContinuousClock.now
        let session = DictationSession(id: UUID().uuidString.lowercased(), gesture: "hold", triggerUptime: 100.0)
        session.recordAudio(at: 100.04)
        _ = session.transition(to: .capturing, uptime: 100.05)
        session.recordPartial(at: 100.25)
        _ = session.transition(to: .finalizing, uptime: 101.0)
        _ = session.transition(to: .delivering, uptime: 101.2)
        session.recordDelivery(evidence: "verified", at: 101.25)

        let logger = DictationLatencyLogger(targetBundleId: "com.apple.TextEdit", session: session, now: { now })
        logger.streamingOutcome = "reused_stream"
        now = now.advanced(by: .milliseconds(250))
        _ = logger.finish(outcome: "success")

        let summary = logger.formattedSummaryForTesting()
        XCTAssertTrue(summary.contains("trig→audio=40ms"))
        XCTAssertTrue(summary.contains("trig→partial=250ms"))
        XCTAssertTrue(summary.contains("stop→final=200ms"))
        XCTAssertTrue(summary.contains("stop→delivery=250ms"))
        XCTAssertTrue(summary.contains("stream=reused_stream"))
        XCTAssertTrue(summary.contains("evidence=verified"))
    }
}
