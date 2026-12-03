import CoreGraphics
import XCTest
@testable import Resonant

final class KeySourceAggregatorTests: XCTestCase {
    func testDeduplicatesPressAndReleaseAcrossThreeSourcesAndLevelChannels() {
        var aggregator = KeySourceAggregator()

        // Space ignores secondary source downs/ups once active and releases on the first valid non-level up.
        XCTAssertEqual(
            aggregator.recordDown(.space, source: .hid, timestamp: 100.150),
            [.down(key: .space, timestamp: 100.150)]
        )
        XCTAssertEqual(aggregator.recordDown(.space, source: .cg, timestamp: 100.152), [])
        XCTAssertEqual(aggregator.recordDown(.space, source: .appKit, timestamp: 100.154), [])
        XCTAssertTrue(aggregator.isDown(.space))
        XCTAssertEqual(aggregator.activeSources(for: .space), [.hid])

        XCTAssertEqual(
            aggregator.recordUp(.space, source: .hid, timestamp: 100.190),
            [.up(key: .space, timestamp: 100.190)]
        )
        XCTAssertFalse(aggregator.isDown(.space))
        XCTAssertEqual(aggregator.activeSources(for: .space), [])
        XCTAssertEqual(aggregator.recordUp(.space, source: .cg, timestamp: 100.192), [])
        XCTAssertEqual(aggregator.recordUp(.space, source: .appKit, timestamp: 100.194), [])

        // Combine edge sources with level-sampled .flags and .poll channels on .trigger.
        XCTAssertEqual(
            aggregator.recordDown(.trigger, source: .hid, timestamp: 200.000),
            [.down(key: .trigger, timestamp: 200.000)]
        )
        XCTAssertEqual(aggregator.recordDown(.trigger, source: .cg, timestamp: 200.002), [])
        XCTAssertEqual(aggregator.recordDown(.trigger, source: .appKit, timestamp: 200.003), [])
        XCTAssertEqual(aggregator.setLevel(.trigger, source: .flags, isDown: true, timestamp: 200.010), [])
        XCTAssertEqual(aggregator.setLevel(.trigger, source: .poll, isDown: true, timestamp: 200.050), [])
        XCTAssertEqual(
            aggregator.activeSources(for: .trigger),
            [.hid, .cg, .appKit, .flags, .poll]
        )

        XCTAssertEqual(aggregator.recordUp(.trigger, source: .hid, timestamp: 200.080), [])
        XCTAssertEqual(aggregator.recordUp(.trigger, source: .cg, timestamp: 200.082), [])
        XCTAssertEqual(aggregator.recordUp(.trigger, source: .appKit, timestamp: 200.084), [])
        XCTAssertEqual(aggregator.setLevel(.trigger, source: .flags, isDown: false, timestamp: 200.090), [])
        XCTAssertTrue(aggregator.isDown(.trigger))

        XCTAssertEqual(
            aggregator.setLevel(.trigger, source: .poll, isDown: false, timestamp: 200.100),
            [.up(key: .trigger, timestamp: 200.100)]
        )
        XCTAssertFalse(aggregator.isDown(.trigger))
        XCTAssertEqual(aggregator.activeSources(for: .trigger), [])
    }

    func testAutorepeatIsIgnoredWhileEmptyAndWhileHeldBeyondEpsilon() {
        var aggregator = KeySourceAggregator()

        XCTAssertEqual(
            aggregator.recordDown(.space, source: .cg, timestamp: 100.000, isAutorepeat: true),
            []
        )
        XCTAssertFalse(aggregator.isDown(.space))
        XCTAssertEqual(aggregator.activeSources(for: .space), [])

        XCTAssertEqual(
            aggregator.setSubKey(.trigger, source: .keyEvent, subKey: 63, isDown: true, timestamp: 100.010, isAutorepeat: true),
            []
        )
        XCTAssertFalse(aggregator.isDown(.trigger))
        XCTAssertFalse(aggregator.isSubKeyDown(.trigger, source: .keyEvent, subKey: 63))

        XCTAssertEqual(
            aggregator.recordDown(.space, source: .hid, timestamp: 100.150),
            [.down(key: .space, timestamp: 100.150)]
        )
        XCTAssertEqual(
            aggregator.recordDown(.space, source: .cg, timestamp: 100.600, isAutorepeat: true),
            []
        )
        XCTAssertEqual(
            aggregator.recordDown(.space, source: .appKit, timestamp: 100.650, isAutorepeat: true),
            []
        )
        // An unflagged repeat down while logical Space is already down is also ignored.
        XCTAssertEqual(
            aggregator.recordDown(.space, source: .hid, timestamp: 100.675, isAutorepeat: false),
            []
        )
        XCTAssertEqual(aggregator.activeSources(for: .space), [.hid])
        XCTAssertEqual(
            aggregator.recordUp(.space, source: .hid, timestamp: 100.700),
            [.up(key: .space, timestamp: 100.700)]
        )
        XCTAssertFalse(aggregator.isDown(.space))

        // Orphaned autorepeat after release is also ignored.
        XCTAssertEqual(
            aggregator.recordDown(.space, source: .appKit, timestamp: 100.750, isAutorepeat: true),
            []
        )
        XCTAssertFalse(aggregator.isDown(.space))
    }

    func testRejectsLateCopiesAfterReleaseIncludingSourceUptimeConversions() {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        XCTAssertGreaterThan(timebase.denom, 0)

        var aggregator = KeySourceAggregator()
        let pressDown: TimeInterval = 100.150
        let pressUp: TimeInterval = 100.190
        let hidDownTicks = UInt64(pressDown * 1_000_000_000 * Double(timebase.denom) / Double(timebase.numer))
        let hidUpTicks = UInt64(pressUp * 1_000_000_000 * Double(timebase.denom) / Double(timebase.numer))
        let cgDownNanos = UInt64(pressDown * 1_000_000_000)
        let cgUpNanos = UInt64(pressUp * 1_000_000_000)

        let hidDownTime = HotkeyManager.sourceUptime(ofMachTicks: hidDownTicks, now: pressDown)
        let hidUpTime = HotkeyManager.sourceUptime(ofMachTicks: hidUpTicks, now: pressUp)

        XCTAssertEqual(
            aggregator.recordDown(.space, source: .hid, timestamp: hidDownTime, consumeInGap: true),
            [.down(key: .space, timestamp: hidDownTime)]
        )
        XCTAssertEqual(
            aggregator.recordUp(.space, source: .hid, timestamp: hidUpTime),
            []
        )

        // 200 ms later via AppKit
        let appKit200msDown = HotkeyManager.sourceUptime(ofAppKitTimestamp: pressDown, now: 100.350)
        let appKit200msUp = HotkeyManager.sourceUptime(ofAppKitTimestamp: pressUp, now: 100.350)
        XCTAssertEqual(aggregator.recordDown(.space, source: .appKit, timestamp: appKit200msDown), [])
        XCTAssertEqual(aggregator.recordUp(.space, source: .appKit, timestamp: appKit200msUp), [])

        // 6 s later via CGEvent nanoseconds
        let cg6sDown = HotkeyManager.sourceUptime(ofNanoseconds: cgDownNanos, now: 106.150)
        let cg6sUp = HotkeyManager.sourceUptime(ofNanoseconds: cgUpNanos, now: 106.190)
        XCTAssertEqual(aggregator.recordDown(.space, source: .cg, timestamp: cg6sDown), [])
        XCTAssertEqual(aggregator.recordUp(.space, source: .cg, timestamp: cg6sUp), [])

        // ~48 minutes later (2900 s) via CGEvent nanoseconds and AppKit
        let lateNow: TimeInterval = 3_000.0
        let cg48MinDown = HotkeyManager.sourceUptime(ofNanoseconds: cgDownNanos, now: lateNow)
        let appKit48MinDown = HotkeyManager.sourceUptime(ofAppKitTimestamp: pressDown, now: lateNow)
        XCTAssertEqual(aggregator.recordDown(.space, source: .cg, timestamp: cg48MinDown), [])
        XCTAssertEqual(aggregator.recordDown(.space, source: .appKit, timestamp: appKit48MinDown), [])
        XCTAssertFalse(aggregator.isDown(.space))

        // ~48 minutes late HID copy after a CG-led consumed gap press
        var cgLed = KeySourceAggregator()
        let cgLedDown = HotkeyManager.sourceUptime(ofNanoseconds: cgDownNanos, now: pressDown)
        let cgLedUp = HotkeyManager.sourceUptime(ofNanoseconds: cgUpNanos, now: pressUp)
        XCTAssertEqual(
            cgLed.recordDown(.space, source: .cg, timestamp: cgLedDown, consumeInGap: true),
            [.down(key: .space, timestamp: cgLedDown)]
        )
        XCTAssertEqual(
            cgLed.recordUp(.space, source: .cg, timestamp: cgLedUp),
            []
        )
        let hid48MinDown = HotkeyManager.sourceUptime(ofMachTicks: hidDownTicks, now: lateNow)
        XCTAssertEqual(cgLed.recordDown(.space, source: .hid, timestamp: hid48MinDown), [])
        XCTAssertFalse(cgLed.isDown(.space))

        // Same-source HID copies within 2 ms of a 1 ms consumed gap press are also rejected.
        var shortHid = KeySourceAggregator()
        XCTAssertEqual(
            shortHid.recordDown(.space, source: .hid, timestamp: 100.150, consumeInGap: true),
            [.down(key: .space, timestamp: 100.150)]
        )
        XCTAssertEqual(shortHid.recordUp(.space, source: .hid, timestamp: 100.151), [])
        XCTAssertEqual(shortHid.recordDown(.space, source: .hid, timestamp: 100.151), [])
        XCTAssertEqual(shortHid.recordDown(.space, source: .hid, timestamp: 100.152), [])
        XCTAssertFalse(shortHid.isDown(.space))
    }

    func testSecondKeyboardPressAfterReleaseAndOverlappingKeyboards() {
        // 1. After consumed gap press releases, a second keyboard press within 10 ms (> 2 ms) -> new .down.
        do {
            var aggregator = KeySourceAggregator()
            XCTAssertEqual(
                aggregator.recordDown(.space, source: .hid, timestamp: 100.150, consumeInGap: true),
                [.down(key: .space, timestamp: 100.150)]
            )
            XCTAssertEqual(
                aggregator.recordUp(.space, source: .hid, timestamp: 100.153),
                []
            )
            XCTAssertEqual(
                aggregator.recordDown(.space, source: .cg, timestamp: 100.158),
                [.down(key: .space, timestamp: 100.158)]
            )
            XCTAssertTrue(aggregator.isDown(.space))
        }

        // 2. Overlapping keyboards A & B: A's late up (< B.down) cannot close B,
        // and B's late copy after B's release still dedupes.
        do {
            var aggregator = KeySourceAggregator()
            XCTAssertEqual(
                aggregator.recordDown(.space, source: .hid, timestamp: 100.004, consumeInGap: true),
                [.down(key: .space, timestamp: 100.004)]
            )
            XCTAssertEqual(aggregator.recordDown(.space, source: .cg, timestamp: 100.004), [])

            // Late up from keyboard A before B's down timestamp must be ignored.
            XCTAssertEqual(aggregator.recordUp(.space, source: .appKit, timestamp: 100.000), [])
            XCTAssertEqual(aggregator.recordUp(.space, source: .cg, timestamp: 100.000), [])

            // B's real release closes B (consumed gap release returns []).
            XCTAssertEqual(aggregator.recordUp(.space, source: .hid, timestamp: 100.050), [])
            XCTAssertFalse(aggregator.isDown(.space))

            // B's late AppKit copy carrying B's original timestamps dedupes.
            XCTAssertEqual(aggregator.recordDown(.space, source: .appKit, timestamp: 100.004), [])
            XCTAssertEqual(aggregator.recordUp(.space, source: .appKit, timestamp: 100.050), [])
            XCTAssertFalse(aggregator.isDown(.space))
        }

        // 3. Ordinary active Space press also ignores a late up stamped earlier than activeDownTimestamp.
        do {
            var aggregator = KeySourceAggregator()
            XCTAssertEqual(
                aggregator.recordDown(.space, source: .hid, timestamp: 100.050),
                [.down(key: .space, timestamp: 100.050)]
            )
            XCTAssertEqual(aggregator.recordUp(.space, source: .appKit, timestamp: 100.000), [])
            XCTAssertTrue(aggregator.isDown(.space))
            XCTAssertEqual(
                aggregator.recordUp(.space, source: .cg, timestamp: 100.080),
                [.up(key: .space, timestamp: 100.080)]
            )
            XCTAssertFalse(aggregator.isDown(.space))
        }
    }

    func testConsumedGapSpaceDroppedUpRecoveryAndActivePressIgnoresUnflaggedRepeat() {
        var aggregator = KeySourceAggregator()

        // 1. Gap-consumed Space with dropped up still admits a genuine new press > 10 ms later,
        //    then ignores unflagged repeats while active, and still dedupes late copies of the gap press.
        XCTAssertEqual(
            aggregator.recordDown(.space, source: .hid, timestamp: 100.15, consumeInGap: true),
            [.down(key: .space, timestamp: 100.15)]
        )
        XCTAssertFalse(aggregator.isDown(.space))

        XCTAssertEqual(
            aggregator.recordDown(.space, source: .cg, timestamp: 100.20),
            [.down(key: .space, timestamp: 100.20)]
        )
        XCTAssertTrue(aggregator.isDown(.space))

        // Unflagged repeat while logical Space is already down is ignored.
        XCTAssertEqual(aggregator.recordDown(.space, source: .hid, timestamp: 100.40), [])
        XCTAssertEqual(aggregator.recordDown(.space, source: .cg, timestamp: 100.60), [])
        XCTAssertTrue(aggregator.isDown(.space))

        // Late copy of the original gap press is still deduped while active or after release.
        XCTAssertEqual(aggregator.recordDown(.space, source: .appKit, timestamp: 100.15), [])
        XCTAssertEqual(
            aggregator.recordUp(.space, source: .cg, timestamp: 100.65),
            [.up(key: .space, timestamp: 100.65)]
        )
        XCTAssertFalse(aggregator.isDown(.space))
        XCTAssertEqual(aggregator.recordDown(.space, source: .appKit, timestamp: 100.15), [])
        XCTAssertFalse(aggregator.isDown(.space))

        // 2. Multi-source .trigger sub-keys preserve all active sources without dropped-up recovery.
        XCTAssertEqual(
            aggregator.setSubKey(.trigger, source: .hid, subKey: 0x03, isDown: true, timestamp: 200.15),
            [.down(key: .trigger, timestamp: 200.15)]
        )
        XCTAssertEqual(
            aggregator.setSubKey(.trigger, source: .cg, subKey: 63, isDown: true, timestamp: 200.20),
            []
        )
        XCTAssertTrue(aggregator.isSubKeyDown(.trigger, source: .hid, subKey: 0x03))
        XCTAssertTrue(aggregator.isSubKeyDown(.trigger, source: .cg, subKey: 63))
        XCTAssertEqual(aggregator.activeSources(for: .trigger), [.hid, .cg])

        XCTAssertEqual(
            aggregator.setSubKey(.trigger, source: .hid, subKey: 0x03, isDown: false, timestamp: 200.25),
            []
        )
        XCTAssertEqual(
            aggregator.setSubKey(.trigger, source: .cg, subKey: 63, isDown: false, timestamp: 200.26),
            [.up(key: .trigger, timestamp: 200.26)]
        )
        XCTAssertFalse(aggregator.isDown(.trigger))
    }

    func testLevelSampledSourcesDoNotTriggerDroppedUpRecoveryWhileHeld() {
        var aggregator = KeySourceAggregator()

        XCTAssertEqual(
            aggregator.recordDown(.trigger, source: .hid, timestamp: 100.15),
            [.down(key: .trigger, timestamp: 100.15)]
        )
        XCTAssertEqual(aggregator.setLevel(.trigger, source: .flags, isDown: true, timestamp: 100.20), [])
        XCTAssertEqual(aggregator.setLevel(.trigger, source: .poll, isDown: true, timestamp: 100.50), [])
        XCTAssertEqual(aggregator.setLevel(.trigger, source: .flags, isDown: true, timestamp: 101.00), [])
        XCTAssertTrue(aggregator.isDown(.trigger))
        XCTAssertEqual(aggregator.activeSources(for: .trigger), [.hid, .flags, .poll])

        XCTAssertEqual(aggregator.recordUp(.trigger, source: .hid, timestamp: 101.05), [])
        XCTAssertEqual(aggregator.setLevel(.trigger, source: .flags, isDown: false, timestamp: 101.06), [])
        XCTAssertEqual(
            aggregator.setLevel(.trigger, source: .poll, isDown: false, timestamp: 101.10),
            [.up(key: .trigger, timestamp: 101.10)]
        )
        XCTAssertFalse(aggregator.isDown(.trigger))
    }

    func testOrdinarySpacePressesAtZeroDeltaSucceedWhileGapConsumedDedupesAllSourcesWithinTwoMs() {
        // 1. Ordinary Space presses down -> up -> down without advancing the clock succeed for same and other sources.
        do {
            var sameSource = KeySourceAggregator()
            XCTAssertEqual(
                sameSource.recordDown(.space, source: .hid, timestamp: 100.150),
                [.down(key: .space, timestamp: 100.150)]
            )
            XCTAssertEqual(
                sameSource.recordUp(.space, source: .hid, timestamp: 100.150),
                [.up(key: .space, timestamp: 100.150)]
            )
            XCTAssertEqual(
                sameSource.recordDown(.space, source: .hid, timestamp: 100.150),
                [.down(key: .space, timestamp: 100.150)]
            )
            XCTAssertTrue(sameSource.isDown(.space))

            var crossSource = KeySourceAggregator()
            XCTAssertEqual(
                crossSource.recordDown(.space, source: .hid, timestamp: 100.150),
                [.down(key: .space, timestamp: 100.150)]
            )
            XCTAssertEqual(
                crossSource.recordUp(.space, source: .hid, timestamp: 100.150),
                [.up(key: .space, timestamp: 100.150)]
            )
            XCTAssertEqual(
                crossSource.recordDown(.space, source: .cg, timestamp: 100.151),
                [.down(key: .space, timestamp: 100.151)]
            )
            XCTAssertTrue(crossSource.isDown(.space))
        }

        // 2. Gap-consumed Space rejects copies within 2 ms from ANY source (including same-source HID).
        do {
            var sameSourceGap = KeySourceAggregator()
            XCTAssertEqual(
                sameSourceGap.recordDown(.space, source: .hid, timestamp: 100.150, consumeInGap: true),
                [.down(key: .space, timestamp: 100.150)]
            )
            XCTAssertEqual(sameSourceGap.recordUp(.space, source: .hid, timestamp: 100.151), [])
            XCTAssertEqual(sameSourceGap.recordDown(.space, source: .hid, timestamp: 100.151), [])
            XCTAssertEqual(sameSourceGap.recordDown(.space, source: .hid, timestamp: 100.152), [])
            XCTAssertFalse(sameSourceGap.isDown(.space))

            var crossSourceGap = KeySourceAggregator()
            XCTAssertEqual(
                crossSourceGap.recordDown(.space, source: .hid, timestamp: 100.150, consumeInGap: true),
                [.down(key: .space, timestamp: 100.150)]
            )
            XCTAssertEqual(crossSourceGap.recordUp(.space, source: .hid, timestamp: 100.151), [])
            XCTAssertEqual(crossSourceGap.recordDown(.space, source: .cg, timestamp: 100.152), [])
            XCTAssertFalse(crossSourceGap.isDown(.space))
            XCTAssertEqual(
                crossSourceGap.recordDown(.space, source: .cg, timestamp: 100.153),
                [.down(key: .space, timestamp: 100.153)]
            )
            XCTAssertTrue(crossSourceGap.isDown(.space))
        }
    }

    func testMultiSubKeyTrackingAndAtomicSiblingModifierSwitch() {
        var aggregator = KeySourceAggregator()

        // Sibling subKeys on one source (left + right Control).
        XCTAssertEqual(
            aggregator.setSubKey(.control, source: .hid, subKey: 59, isDown: true, timestamp: 100.00),
            [.down(key: .control, timestamp: 100.00)]
        )
        XCTAssertEqual(
            aggregator.setSubKey(.control, source: .hid, subKey: 62, isDown: true, timestamp: 100.10),
            []
        )
        XCTAssertTrue(aggregator.isDown(.control))
        XCTAssertTrue(aggregator.isSubKeyDown(.control, source: .hid, subKey: 59))
        XCTAssertTrue(aggregator.isSubKeyDown(.control, source: .hid, subKey: 62))

        XCTAssertEqual(
            aggregator.setSubKey(.control, source: .hid, subKey: 59, isDown: false, timestamp: 100.20),
            []
        )
        XCTAssertTrue(aggregator.isDown(.control))
        XCTAssertFalse(aggregator.isSubKeyDown(.control, source: .hid, subKey: 59))
        XCTAssertTrue(aggregator.isSubKeyDown(.control, source: .hid, subKey: 62))

        XCTAssertEqual(
            aggregator.setSubKey(.control, source: .hid, subKey: 62, isDown: false, timestamp: 100.30),
            [.up(key: .control, timestamp: 100.30)]
        )
        XCTAssertFalse(aggregator.isDown(.control))
        XCTAssertFalse(aggregator.isSubKeyDown(.control, source: .hid, subKey: 62))

        // Atomic updateSubKeys switching between Left Command (55) and Right Command (54) never flickers.
        XCTAssertEqual(
            aggregator.updateSubKeys(
                .trigger,
                source: .flags,
                updates: [(subKey: 55, isDown: true)],
                timestamp: 200.00
            ),
            [.down(key: .trigger, timestamp: 200.00)]
        )
        XCTAssertEqual(
            aggregator.updateSubKeys(
                .trigger,
                source: .flags,
                updates: [(subKey: 55, isDown: false), (subKey: 54, isDown: true)],
                timestamp: 200.20
            ),
            []
        )
        XCTAssertTrue(aggregator.isDown(.trigger))
        XCTAssertFalse(aggregator.isSubKeyDown(.trigger, source: .flags, subKey: 55))
        XCTAssertTrue(aggregator.isSubKeyDown(.trigger, source: .flags, subKey: 54))

        XCTAssertEqual(
            aggregator.updateSubKeys(
                .trigger,
                source: .flags,
                updates: [(subKey: 54, isDown: false)],
                timestamp: 200.30
            ),
            [.up(key: .trigger, timestamp: 200.30)]
        )
        XCTAssertFalse(aggregator.isDown(.trigger))
        XCTAssertFalse(aggregator.isSubKeyDown(.trigger, source: .flags, subKey: 54))
    }

    func testClearAndResetAndPerKeyIsolation() {
        var aggregator = KeySourceAggregator()

        XCTAssertEqual(
            aggregator.recordDown(.control, source: .flags, timestamp: 100.00),
            [.down(key: .control, timestamp: 100.00)]
        )
        XCTAssertEqual(
            aggregator.recordDown(.space, source: .hid, timestamp: 100.10, consumeInGap: true),
            [.down(key: .space, timestamp: 100.10)]
        )
        XCTAssertEqual(
            aggregator.recordUp(.space, source: .hid, timestamp: 100.20),
            []
        )

        // Clearing active state while preserving history keeps consumed-gap-Space dedupe intact.
        aggregator.clear(.control, clearHistory: false)
        XCTAssertFalse(aggregator.isDown(.control))
        aggregator.clear(.space, clearHistory: false)
        XCTAssertEqual(aggregator.recordDown(.space, source: .cg, timestamp: 100.15), [])

        // Clearing history resets to initial state.
        aggregator.reset(clearHistory: true)
        XCTAssertEqual(aggregator, KeySourceAggregator())
        XCTAssertEqual(
            aggregator.recordDown(.space, source: .cg, timestamp: 100.15),
            [.down(key: .space, timestamp: 100.15)]
        )
    }

    func testCustomKeySharedSubKeySlotAndKeyEventSingleSlot() {
        var aggregator = KeySourceAggregator()
        XCTAssertFalse(KeyInputSource.customKey.isLevelSampled)

        // Shared .customKey slot tracks sub-keys across CG and AppKit; two downs on F1 (122) release on one up.
        XCTAssertEqual(
            aggregator.setSubKey(.trigger, source: .customKey, subKey: 122, isDown: true, timestamp: 100.00),
            [.down(key: .trigger, timestamp: 100.00)]
        )
        XCTAssertEqual(
            aggregator.setSubKey(.trigger, source: .customKey, subKey: 122, isDown: true, timestamp: 100.02),
            []
        )
        XCTAssertEqual(
            aggregator.setSubKey(.trigger, source: .customKey, subKey: 122, isDown: true, timestamp: 100.04, isAutorepeat: true),
            []
        )
        XCTAssertTrue(aggregator.isSubKeyDown(.trigger, source: .customKey, subKey: 122))
        XCTAssertEqual(
            aggregator.setSubKey(.trigger, source: .customKey, subKey: 122, isDown: false, timestamp: 100.10),
            [.up(key: .trigger, timestamp: 100.10)]
        )
        XCTAssertFalse(aggregator.isDown(.trigger))

        // Distinct non-modifier custom keys in .customKey stay down until all sub-keys release.
        XCTAssertEqual(
            aggregator.setSubKey(.trigger, source: .customKey, subKey: 122, isDown: true, timestamp: 101.00),
            [.down(key: .trigger, timestamp: 101.00)]
        )
        XCTAssertEqual(
            aggregator.setSubKey(.trigger, source: .customKey, subKey: 120, isDown: true, timestamp: 101.02),
            []
        )
        XCTAssertEqual(
            aggregator.setSubKey(.trigger, source: .customKey, subKey: 122, isDown: false, timestamp: 101.08),
            []
        )
        XCTAssertTrue(aggregator.isDown(.trigger))
        XCTAssertEqual(
            aggregator.setSubKey(.trigger, source: .customKey, subKey: 120, isDown: false, timestamp: 101.12),
            [.up(key: .trigger, timestamp: 101.12)]
        )
        XCTAssertFalse(aggregator.isDown(.trigger))

        // Single .keyEvent slot collapses multiple downs into one slot and releases on the first up,
        // while staying independent of other sources such as .flags.
        XCTAssertEqual(
            aggregator.recordDown(.trigger, source: .keyEvent, timestamp: 200.00),
            [.down(key: .trigger, timestamp: 200.00)]
        )
        XCTAssertEqual(
            aggregator.recordDown(.trigger, source: .keyEvent, timestamp: 200.02),
            []
        )
        XCTAssertEqual(
            aggregator.recordDown(.trigger, source: .keyEvent, timestamp: 200.04, isAutorepeat: true),
            []
        )
        XCTAssertEqual(aggregator.activeSources(for: .trigger), [.keyEvent])
        XCTAssertEqual(
            aggregator.recordUp(.trigger, source: .keyEvent, timestamp: 200.10),
            [.up(key: .trigger, timestamp: 200.10)]
        )
        XCTAssertEqual(
            aggregator.recordUp(.trigger, source: .keyEvent, timestamp: 200.11),
            []
        )
        XCTAssertFalse(aggregator.isDown(.trigger))

        XCTAssertEqual(
            aggregator.recordDown(.trigger, source: .keyEvent, timestamp: 300.00),
            [.down(key: .trigger, timestamp: 300.00)]
        )
        XCTAssertEqual(
            aggregator.recordDown(.trigger, source: .flags, timestamp: 300.02),
            []
        )
        XCTAssertEqual(
            aggregator.recordUp(.trigger, source: .keyEvent, timestamp: 300.10),
            []
        )
        XCTAssertTrue(aggregator.isDown(.trigger))
        XCTAssertEqual(aggregator.activeSources(for: .trigger), [.flags])
        XCTAssertEqual(
            aggregator.recordUp(.trigger, source: .flags, timestamp: 300.15),
            [.up(key: .trigger, timestamp: 300.15)]
        )
        XCTAssertFalse(aggregator.isDown(.trigger))
    }

    func testReleasedOrdinarySpaceRejectsStaleCopiesPredatingUpWhileAllowingNewPressesAtOrAfterUp() {
        var aggregator = KeySourceAggregator()

        // HID down at 100.150 followed by HID up at 100.190 records lastReleasedUpTimestamp = 100.190.
        XCTAssertEqual(
            aggregator.recordDown(.space, source: .hid, timestamp: 100.150),
            [.down(key: .space, timestamp: 100.150)]
        )
        XCTAssertEqual(
            aggregator.recordUp(.space, source: .hid, timestamp: 100.190),
            [.up(key: .space, timestamp: 100.190)]
        )
        XCTAssertFalse(aggregator.isDown(.space))

        // Delayed CG/AppKit copies from the same physical press arrive with timestamps < 100.190 and are ignored.
        XCTAssertEqual(aggregator.recordDown(.space, source: .cg, timestamp: 100.149), [])
        XCTAssertEqual(aggregator.recordDown(.space, source: .cg, timestamp: 100.150), [])
        XCTAssertEqual(aggregator.recordDown(.space, source: .cg, timestamp: 100.152), [])
        XCTAssertEqual(aggregator.recordDown(.space, source: .appKit, timestamp: 100.189), [])
        XCTAssertEqual(aggregator.recordUp(.space, source: .cg, timestamp: 100.190), [])
        XCTAssertEqual(aggregator.recordUp(.space, source: .appKit, timestamp: 100.190), [])
        XCTAssertFalse(aggregator.isDown(.space))

        // Level-sampled sources unaffected; genuinely newer press at exact release timestamp succeeds.
        XCTAssertEqual(
            aggregator.recordDown(.space, source: .hid, timestamp: 100.190),
            [.down(key: .space, timestamp: 100.190)]
        )
        XCTAssertEqual(
            aggregator.recordUp(.space, source: .hid, timestamp: 100.220),
            [.up(key: .space, timestamp: 100.220)]
        )

        // Newer stop press after release succeeds, while clearHistory: false preserves lastReleasedUpTimestamp.
        aggregator.clear(.space, clearHistory: false)
        XCTAssertEqual(aggregator.recordDown(.space, source: .cg, timestamp: 100.200), [])
        XCTAssertEqual(
            aggregator.recordDown(.space, source: .cg, timestamp: 100.250),
            [.down(key: .space, timestamp: 100.250)]
        )
        XCTAssertEqual(
            aggregator.recordUp(.space, source: .cg, timestamp: 100.260),
            [.up(key: .space, timestamp: 100.260)]
        )

        // Clearing history resets aggregator completely back to empty default state.
        aggregator.reset(clearHistory: true)
        XCTAssertEqual(aggregator, KeySourceAggregator())
        XCTAssertEqual(
            aggregator.recordDown(.space, source: .cg, timestamp: 100.150),
            [.down(key: .space, timestamp: 100.150)]
        )
    }
}
