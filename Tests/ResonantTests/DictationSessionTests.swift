import CoreGraphics
import XCTest
@testable import Resonant

@MainActor
final class DictationSessionTests: XCTestCase {
    func testHoldAndToggleShareStagesAndMeasureStopSeparatelyFromSpeech() {
        for gesture in ["hold", "toggle"] {
            let session = DictationSession(gesture: gesture, triggerUptime: 10)
            session.recordAudio(at: 10.04)
            XCTAssertTrue(session.transition(to: .capturing, uptime: 10.05))
            session.recordPartial(at: 10.8)
            XCTAssertTrue(session.transition(to: .finalizing, uptime: 20))
            XCTAssertTrue(session.claimResultProcessing())
            XCTAssertFalse(session.claimResultProcessing(), "A duplicate result must not paste or persist twice")
            XCTAssertTrue(session.transition(to: .delivering, uptime: 20.2))
            session.recordDelivery(evidence: "dispatched_unverified", at: 20.3)
            XCTAssertTrue(session.transition(to: .completed, uptime: 20.3))
            var event = PerformanceExperiments.DictationLatencyEvent()
            session.apply(to: &event)
            XCTAssertEqual(event.triggerToAudioMs, 40)
            XCTAssertEqual(event.triggerToPartialMs, 800)
            XCTAssertEqual(event.stopToFinalTextMs, 200)
            XCTAssertEqual(event.stopToDeliveryMs, 300)
            XCTAssertEqual(event.deliveryEvidence, "dispatched_unverified")
            XCTAssertFalse(session.transition(to: .delivering))
        }
    }

    func testReleaseDuringStartupAndLateCallbacksCannotReopenCancelledSession() {
        let session = DictationSession(gesture: "hold", triggerUptime: 1)
        XCTAssertTrue(session.transition(to: .finalizing, uptime: 1.02))
        XCTAssertFalse(session.transition(to: .capturing))
        XCTAssertTrue(session.transition(to: .cancelled))
        session.recordPartial(at: 2)
        session.recordDelivery(evidence: "verified", at: 3)
        XCTAssertNil(session.firstPartialUptime)
        XCTAssertNil(session.deliveryUptime)
        XCTAssertFalse(session.transition(to: .delivering))
    }

    func testStopOnAnotherClockIsNotReported() {
        // A stop stamped at 2.4% of the uptime (a CGEvent timestamp read as
        // nanoseconds on Apple Silicon) once reported 38 hours.
        let session = DictationSession(gesture: "hold", triggerUptime: 3_395)
        XCTAssertTrue(session.transition(to: .finalizing, uptime: 3_395.2))
        XCTAssertTrue(session.transition(to: .delivering, uptime: 141_462))
        session.recordDelivery(evidence: "verified", at: 141_462.1)
        var event = PerformanceExperiments.DictationLatencyEvent()
        session.apply(to: &event)
        XCTAssertNil(event.stopToDeliveryMs)
        XCTAssertNil(event.stopToFinalTextMs)
    }

    func testEventTimestampTicksBecomeUptime() {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let now: TimeInterval = 141_462
        // The tap's timestamp for a key released 30 ms ago, in mach ticks.
        let ticks = CGEventTimestamp((now - 0.03) * 1_000_000_000 * Double(timebase.denom) / Double(timebase.numer))
        XCTAssertEqual(HotkeyManager.uptime(ofEventTimestamp: ticks, now: now), now - 0.03, accuracy: 0.001)
        // Nanosecond timestamps also convert when mach ticks fall outside skew.
        let nanos = CGEventTimestamp((now - 0.03) * 1_000_000_000)
        XCTAssertEqual(HotkeyManager.uptime(ofEventTimestamp: nanos, now: now), now - 0.03, accuracy: 0.001)
        // Nothing usable: the clock stands in.
        XCTAssertEqual(HotkeyManager.uptime(ofEventTimestamp: 0, now: now), now)
        XCTAssertEqual(HotkeyManager.uptime(ofEventTimestamp: 3_000, now: now), now)
    }

    func testSpaceSourceUptimeKeepsOriginalPressTimeWhenDeliveredLate() {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let now: TimeInterval = 141_462
        // A copy of a Space press delivered 6 s late (past maximumEventClockSkew).
        let staleTicks = CGEventTimestamp((now - 6) * 1_000_000_000 * Double(timebase.denom) / Double(timebase.numer))
        // Latency clock substitutes now...
        XCTAssertEqual(HotkeyManager.uptime(ofEventTimestamp: staleTicks, now: now), now)
        // ...but the dedupe clock keeps the original press time.
        XCTAssertEqual(HotkeyManager.sourceUptime(ofEventTimestamp: staleTicks, now: now), now - 6, accuracy: 0.001)
        let staleNanos = CGEventTimestamp((now - 6) * 1_000_000_000)
        XCTAssertEqual(HotkeyManager.sourceUptime(ofEventTimestamp: staleNanos, now: now), now - 6, accuracy: 0.001)
        XCTAssertEqual(HotkeyManager.sourceUptime(ofAppKitTimestamp: now - 6, now: now), now - 6)
        // In-window and missing timestamps behave like uptime(ofEventTimestamp:).
        let freshTicks = CGEventTimestamp((now - 0.03) * 1_000_000_000 * Double(timebase.denom) / Double(timebase.numer))
        XCTAssertEqual(HotkeyManager.sourceUptime(ofEventTimestamp: freshTicks, now: now), now - 0.03, accuracy: 0.001)
        XCTAssertEqual(HotkeyManager.sourceUptime(ofEventTimestamp: 0, now: now), now)
        XCTAssertEqual(HotkeyManager.sourceUptime(ofAppKitTimestamp: 0, now: now), now)
        // Future-dated values are a misread clock: now stands in.
        XCTAssertEqual(HotkeyManager.sourceUptime(ofAppKitTimestamp: now + 60, now: now), now)
        let futureTicks = CGEventTimestamp((now + 60) * 1_000_000_000 * Double(timebase.denom) / Double(timebase.numer))
        XCTAssertEqual(HotkeyManager.sourceUptime(ofEventTimestamp: futureTicks, now: now), now)
        let futureNanos = CGEventTimestamp((now + 60) * 1_000_000_000)
        XCTAssertEqual(HotkeyManager.sourceUptime(ofEventTimestamp: futureNanos, now: now), now)

        // Known encodings (HID = mach ticks, CG = nanoseconds) need no inference,
        // so even a copy delivered ~48 minutes late keeps its true press time.
        let longAgo: TimeInterval = 100
        let lateNow: TimeInterval = 3_000
        let oldTicks = UInt64(longAgo * 1_000_000_000 * Double(timebase.denom) / Double(timebase.numer))
        XCTAssertEqual(HotkeyManager.sourceUptime(ofMachTicks: oldTicks, now: lateNow), longAgo, accuracy: 0.001)
        XCTAssertEqual(HotkeyManager.sourceUptime(ofNanoseconds: UInt64(longAgo * 1_000_000_000), now: lateNow), longAgo, accuracy: 0.001)
        XCTAssertEqual(HotkeyManager.sourceUptime(ofNanoseconds: UInt64((now - 0.03) * 1_000_000_000), now: now), now - 0.03, accuracy: 0.001)
        XCTAssertEqual(HotkeyManager.sourceUptime(ofMachTicks: futureTicks, now: now), now)
        XCTAssertEqual(HotkeyManager.sourceUptime(ofNanoseconds: futureNanos, now: now), now)
        XCTAssertEqual(HotkeyManager.sourceUptime(ofMachTicks: 0, now: now), now)
        XCTAssertEqual(HotkeyManager.sourceUptime(ofNanoseconds: 0, now: now), now)
    }
}
