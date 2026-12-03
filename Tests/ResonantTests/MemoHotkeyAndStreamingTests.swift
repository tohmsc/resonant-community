import Defaults
import XCTest
@testable import Resonant

@MainActor
final class MemoHotkeyAndStreamingTests: XCTestCase {

    // MARK: - SettingsManager memo live transcript preview

    func testMemoLiveTranscriptPreviewDefaultsTruePersistsAndPostsNotification() {
        let settings = SettingsManager.shared
        let suite = AppDefaults.suite
        let original = settings.memoLiveTranscriptPreviewEnabled

        defer {
            settings.memoLiveTranscriptPreviewEnabled = original
        }

        XCTAssertTrue(Defaults.Keys.memoLiveTranscriptPreviewEnabled.defaultValue)
        XCTAssertTrue(SettingsManager.defaultsBackedKeys.contains("memoLiveTranscriptPreviewEnabled"))
        XCTAssertTrue(AppDefaults.managedKeys.contains("memoLiveTranscriptPreviewEnabled"))

        let notificationExpectation = expectation(description: "memoLiveTranscriptPreviewChanged posted")
        let observer = NotificationCenter.default.addObserver(
            forName: .memoLiveTranscriptPreviewChanged,
            object: nil,
            queue: .main
        ) { _ in
            notificationExpectation.fulfill()
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        settings.memoLiveTranscriptPreviewEnabled = false
        wait(for: [notificationExpectation], timeout: 1.0)

        XCTAssertFalse(settings.memoLiveTranscriptPreviewEnabled)
        XCTAssertFalse(Defaults[.memoLiveTranscriptPreviewEnabled])
        XCTAssertFalse(suite.bool(forKey: "memoLiveTranscriptPreviewEnabled"))

        // Overwrite raw suite value and confirm persistUserDefaultsBackedValues flushes it back.
        suite.set(true, forKey: "memoLiveTranscriptPreviewEnabled")
        settings.persistUserDefaultsBackedValues()
        XCTAssertFalse(suite.bool(forKey: "memoLiveTranscriptPreviewEnabled"))
    }

    // MARK: - Notch / OriginalNotchVisuals memo live transcript streaming

    func testMinimalStripRendersRecordingLiveTextDuringMemoAndSuppressesWhenNil() {
        let liveRow = MinimalStrip.belowNotchRow(
            mode: "memo",
            statusText: "Memo · holding fn",
            isError: false,
            hasNotice: false,
            isHotMic: false,
            hotMicLiveText: nil,
            recordingLiveText: "Remember to send the design doc",
            recordingHint: nil
        )
        XCTAssertEqual(
            liveRow,
            MinimalStrip.BelowNotchRow(text: "Remember to send the design doc", isHint: false)
        )

        // Live words take precedence over a hint during memo recording.
        let liveOverHintRow = MinimalStrip.belowNotchRow(
            mode: "memo",
            statusText: "Memo · holding fn",
            isError: false,
            hasNotice: false,
            isHotMic: false,
            hotMicLiveText: nil,
            recordingLiveText: "Call Alex tomorrow",
            recordingHint: "No voice in memo yet."
        )
        XCTAssertEqual(
            liveOverHintRow,
            MinimalStrip.BelowNotchRow(text: "Call Alex tomorrow", isHint: false)
        )

        // When memo live preview is off, recordingLiveText stays nil so no text row renders.
        let suppressedRow = MinimalStrip.belowNotchRow(
            mode: "memo",
            statusText: "Memo · holding fn",
            isError: false,
            hasNotice: false,
            isHotMic: false,
            hotMicLiveText: nil,
            recordingLiveText: nil,
            recordingHint: nil
        )
        XCTAssertNil(suppressedRow)
    }

    func testNotchCoordinatorExpandsAndClearsLiveTextDuringMemoMode() {
        let coordinator = NotchCoordinator()
        coordinator.setState(.recording(mode: .memo, level: 0.3, elapsed: 1))
        let baseSize = coordinator.preferredSize(for: .notch)

        coordinator.recordingLiveText = "Buy coffee beans on the way home"
        let streamingSize = coordinator.preferredSize(for: .notch)
        XCTAssertGreaterThan(streamingSize.height, baseSize.height)

        // Audio level updates during memo preserve live text.
        coordinator.setState(.recording(mode: .memo, level: 0.6, elapsed: 2))
        XCTAssertEqual(coordinator.recordingLiveText, "Buy coffee beans on the way home")

        // Turning off preview mid-memo clears live text and restores compact memo height.
        coordinator.recordingLiveText = nil
        XCTAssertEqual(coordinator.preferredSize(for: .notch), baseSize)

        // Ending recording clears live text.
        coordinator.recordingLiveText = "Final thought"
        coordinator.setState(.processing(progress: 0, stage: "Saving memo…"))
        XCTAssertNil(coordinator.recordingLiveText)
    }

    // MARK: - HotkeyManager Trigger + Control (both orders, hold & toggle)

    func testHoldModeControlThenTriggerStartsAndEndsMemoEvenIfControlReleasesFirst() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .hold)
        manager.onDictationStart = { events.append("dictationStart") }
        manager.onDictationEnd = { events.append("dictationEnd") }
        manager.onMemoStart = { events.append("memoStart") }
        manager.onMemoEnd = { events.append("memoEnd") }

        // Control down first, then Right Option down
        manager.debugSimulateFlagsChanged(
            function: false, shift: false, control: true, option: false,
            keyCode: 59, deviceKeyCodes: [59]
        )
        manager.debugSimulateFlagsChanged(
            function: false, shift: false, control: true, option: true,
            keyCode: 61, deviceKeyCodes: [59, 61]
        )
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: false)
        XCTAssertEqual(events, ["memoStart"])
        XCTAssertEqual(manager.debugActiveMode, .memo)

        // Release Control while still holding Trigger: activeMode must remain .memo!
        manager.debugSimulateFlagsChanged(
            function: false, shift: false, control: false, option: true,
            keyCode: 59, deviceKeyCodes: [61]
        )
        await flushCallbacks()
        XCTAssertEqual(manager.debugActiveMode, .memo)

        // Release Trigger -> must fire memoEnd, never dictationEnd
        manager.debugSimulateFlagsChanged(
            function: false, shift: false, control: false, option: false,
            keyCode: 61, deviceKeyCodes: []
        )
        await flushCallbacks()

        XCTAssertEqual(events, ["memoStart", "memoEnd"])
    }

    func testHoldModeTriggerSlightlyBeforeControlDuringGracePromotesCleanlyToMemo() async throws {
        let clock = MemoCommandChordClock()
        let sleeping = expectation(description: "command grace waiting")
        clock.onSleep = { sleeping.fulfill() }

        let manager = HotkeyManager(commandChordSleep: { await clock.sleep(for: $0) })
        var events: [String] = []

        manager.debugConfigure(trigger: .fn, mode: .hold)
        manager.debugSetCurrentKeyState(false, for: 63)
        manager.debugSetCurrentKeyState(false, for: 0xB3)
        manager.onCommandToggle = {}
        manager.onDictationStart = { events.append("dictationStart") }
        manager.onDictationEnd = { events.append("dictationEnd") }
        manager.onMemoStart = { events.append("memoStart") }
        manager.onMemoEnd = { events.append("memoEnd") }

        // Press Fn slightly before Control
        manager.debugSimulateFlagsChanged(function: true, shift: false, control: false, keyCode: 63)
        await fulfillment(of: [sleeping], timeout: 2)
        defer { clock.advance(by: .seconds(1)) }
        XCTAssertTrue(events.isEmpty)

        // Press Control 40ms later while Fn is held
        clock.advance(by: .milliseconds(40))
        manager.debugSimulateFlagsChanged(
            function: true, shift: false, control: true, keyCode: 59, deviceKeyCodes: [59]
        )
        await flushCallbacks()

        XCTAssertEqual(events, ["memoStart"])
        XCTAssertEqual(manager.debugActiveMode, .memo)

        // Release Control first, then Fn
        manager.debugSimulateFlagsChanged(function: true, shift: false, control: false, keyCode: 59, deviceKeyCodes: [])
        await flushCallbacks()
        XCTAssertEqual(manager.debugActiveMode, .memo)

        manager.debugSimulateTriggerUp()
        await flushCallbacks()
        XCTAssertEqual(events, ["memoStart", "memoEnd"])
    }

    func testHoldModeTriggerSlightlyBeforeControlWithoutCommandGracePromotesToMemoWithinWindow() async {
        var now: TimeInterval = 100
        let manager = HotkeyManager(now: { now })
        let started = expectation(description: "dictation started")
        let promoted = expectation(description: "dictation promoted to memo")
        let ended = expectation(description: "memo ended")
        var events: [String] = []
        var promoteCalls = 0

        manager.debugConfigure(trigger: .rightOption, mode: .hold)
        manager.onDictationStart = {
            events.append("dictationStart")
            started.fulfill()
        }
        manager.onDictationEnd = { events.append("dictationEnd") }
        manager.onMemoStart = { events.append("memoStart") }
        manager.onMemoEnd = {
            events.append("memoEnd")
            ended.fulfill()
        }
        manager.onPromoteDictationToMemo = {
            promoteCalls += 1
            events.append("promotedToMemo")
            promoted.fulfill()
            return true
        }

        // Press Trigger first
        manager.debugSimulateFlagsChanged(
            function: false, shift: false, control: false, option: true,
            keyCode: 61, deviceKeyCodes: [61]
        )
        await fulfillment(of: [started], timeout: 2)
        XCTAssertEqual(events, ["dictationStart"])

        // Press Control 20 ms after the trigger within the 120 ms chord window.
        now += 0.020
        manager.debugSimulateFlagsChanged(
            function: false, shift: false, control: true, option: true,
            keyCode: 59, deviceKeyCodes: [59, 61]
        )
        await fulfillment(of: [promoted], timeout: 2)

        XCTAssertEqual(promoteCalls, 1)
        XCTAssertEqual(manager.debugActiveMode, .memo)

        // Release Control, then release Trigger -> must end as memo
        manager.debugSimulateFlagsChanged(
            function: false, shift: false, control: false, option: true,
            keyCode: 59, deviceKeyCodes: [61]
        )
        manager.debugSimulateFlagsChanged(
            function: false, shift: false, control: false, option: false,
            keyCode: 61, deviceKeyCodes: []
        )
        await fulfillment(of: [ended], timeout: 2)

        XCTAssertEqual(events, ["dictationStart", "promotedToMemo", "memoEnd"])
    }

    func testToggleModeTriggerThenControlStartsAndEndsMemo() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .fn, mode: .toggle)
        manager.onDictationStart = { events.append("dictationStart") }
        manager.onDictationEnd = { events.append("dictationEnd") }
        manager.onMemoStart = { events.append("memoStart") }
        manager.onMemoEnd = { events.append("memoEnd") }

        // Press Fn slightly before Control in toggle mode
        manager.debugSimulateFlagsChanged(function: true, shift: false, control: false, keyCode: 63)
        await flushCallbacks()
        XCTAssertTrue(events.isEmpty, "Fn alone in toggle mode waits for release")

        // Press Control while Fn is held -> must start memo immediately
        manager.debugSimulateFlagsChanged(
            function: true, shift: false, control: true, keyCode: 59, deviceKeyCodes: [59]
        )
        await flushCallbacks()
        XCTAssertEqual(events, ["memoStart"])
        XCTAssertEqual(manager.debugActiveMode, .memo)

        // Release Control while still holding Fn -> must stay in memo
        manager.debugSimulateFlagsChanged(function: true, shift: false, control: false, keyCode: 59, deviceKeyCodes: [])
        await flushCallbacks()
        XCTAssertEqual(manager.debugActiveMode, .memo)

        // Release Fn -> must end memo, NOT start dictation
        manager.debugSimulateFlagsChanged(function: false, shift: false, control: false, keyCode: 63)
        await flushCallbacks()
        XCTAssertEqual(events, ["memoStart", "memoEnd"])
    }

    // MARK: - Trigger + Control + Spacebar lock (HID & keyEvent, hold & toggle)

    func testHoldModeTriggerControlHIDSpaceLocksMemoAndTriggerTapStopsIt() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .fn, mode: .hold)
        manager.debugSetCurrentKeyState(false, for: 63)
        manager.debugSetCurrentKeyState(false, for: 0xB3)
        manager.onMemoStart = { events.append("memoStart") }
        manager.onRecordingLock = { events.append("lock") }
        manager.onMemoEnd = { events.append("memoEnd") }

        // Hold Fn + Control via HID, then tap Spacebar via HID 0x2C (as when macOS swallows Ctrl+Space)
        manager.debugSimulateHIDControlDown()
        manager.debugSimulateHIDFnDown()
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: false)
        XCTAssertEqual(events, ["memoStart"])

        manager.debugSimulateHIDSpaceDown()
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: true)
        manager.debugSimulateHIDSpaceUp()
        manager.debugSimulateHIDControlUp()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["memoStart", "lock"])
        XCTAssertTrue(manager.isRecordingLocked)
        XCTAssertEqual(manager.debugActiveMode, .memo)

        // Tap Trigger again to stop & save locked memo
        manager.debugSimulateTriggerDown()
        await flushCallbacks()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["memoStart", "lock", "memoEnd"])
        XCTAssertFalse(manager.isRecordingLocked)
    }

    func testHoldModeTriggerControlKeyEventSpaceLocksAndStopsMemoCleanly() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .hold)
        manager.onMemoStart = { events.append("memoStart") }
        manager.onRecordingLock = { events.append("lock") }
        manager.onMemoEnd = { events.append("memoEnd") }

        // Control + Right Option + Space via keyEvent (CGEventTap / NSEvent path)
        manager.debugSimulateFlagsChanged(
            function: false, shift: false, control: true, option: false,
            keyCode: 59, deviceKeyCodes: [59]
        )
        manager.debugSimulateFlagsChanged(
            function: false, shift: false, control: true, option: true,
            keyCode: 61, deviceKeyCodes: [59, 61]
        )
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: false)

        manager.debugSimulateSpaceKeyDown()
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: true)
        manager.debugSimulateSpaceKeyUp()
        manager.debugSimulateFlagsChanged(
            function: false, shift: false, control: false, option: false,
            keyCode: 61, deviceKeyCodes: []
        )
        await flushCallbacks()

        XCTAssertEqual(events, ["memoStart", "lock"])
        XCTAssertTrue(manager.isRecordingLocked)

        // Press Trigger + Control + Spacebar again to stop locked memo
        manager.debugSimulateFlagsChanged(
            function: false, shift: false, control: true, option: true,
            keyCode: 61, deviceKeyCodes: [59, 61]
        )
        manager.debugSimulateSpaceKeyDown()
        await flushCallbacks()
        manager.debugSimulateSpaceKeyUp()
        manager.debugSimulateFlagsChanged(
            function: false, shift: false, control: false, option: false,
            keyCode: 61, deviceKeyCodes: []
        )
        await flushCallbacks()

        XCTAssertEqual(events, ["memoStart", "lock", "memoEnd"])
        XCTAssertFalse(manager.isRecordingLocked)
    }

    func testToggleModeTriggerControlHIDSpaceLocksAndStopsMemoWithoutPriorSync() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .fn, mode: .toggle)
        manager.onDictationStart = { events.append("dictationStart") }
        manager.onMemoStart = { events.append("memoStart") }
        manager.onRecordingLock = { events.append("lock") }
        manager.onMemoEnd = { events.append("memoEnd") }

        // Press Fn then Control in toggle mode
        manager.debugSimulateHIDFnDown()
        manager.debugSimulateHIDControlDown()
        await flushCallbacks()
        XCTAssertEqual(events, ["memoStart"])

        // Tap Spacebar via HID 0x2C even before syncRecordingState(isActive: true) runs
        manager.debugSimulateHIDSpaceDown()
        await flushCallbacks()
        manager.debugSimulateHIDSpaceUp()
        manager.debugSimulateHIDControlUp()
        manager.debugSimulateHIDFnUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["memoStart", "lock"])
        XCTAssertTrue(manager.isRecordingLocked)

        // Stop with Trigger + Control + Spacebar via HID
        manager.debugSimulateHIDControlDown()
        manager.debugSimulateHIDFnDown()
        manager.debugSimulateHIDSpaceDown()
        await flushCallbacks()
        manager.debugSimulateHIDSpaceUp()
        manager.debugSimulateHIDControlUp()
        manager.debugSimulateHIDFnUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["memoStart", "lock", "memoEnd"])
        XCTAssertFalse(manager.isRecordingLocked)
    }

    func testCustomTriggerControlHIDSpaceLocksMemo() async {
        let manager = HotkeyManager()
        var events: [String] = []

        // F1 (keyCode 122) custom trigger
        manager.debugConfigure(trigger: .custom(keyCode: 122), mode: .hold)
        manager.onMemoStart = { events.append("memoStart") }
        manager.onRecordingLock = { events.append("lock") }
        manager.onMemoEnd = { events.append("memoEnd") }

        manager.debugSimulateHIDControlDown()
        manager.debugSimulateTriggerKeyDown(keyCode: 122)
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: false)

        manager.debugSimulateHIDSpaceDown()
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: true)
        manager.debugSimulateHIDSpaceUp()
        manager.debugSimulateHIDControlUp()
        manager.debugSimulateTriggerKeyUp(keyCode: 122)
        await flushCallbacks()

        XCTAssertEqual(events, ["memoStart", "lock"])
        XCTAssertTrue(manager.isRecordingLocked)
    }

    func testHoldLockDisabledPreventsMemoSpaceLock() async {
        let manager = HotkeyManager()
        var events: [String] = []

        manager.debugConfigure(trigger: .rightOption, mode: .hold, holdToTalkLockEnabled: false)
        manager.onMemoStart = { events.append("memoStart") }
        manager.onRecordingLock = { events.append("lock") }
        manager.onMemoEnd = { events.append("memoEnd") }

        manager.debugSimulateTriggerDown(controlHeld: true)
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: false)
        manager.debugSimulateSpaceKeyDown()
        await flushCallbacks()
        manager.debugSimulateSpaceKeyUp()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()

        XCTAssertEqual(events, ["memoStart", "memoEnd"])
        XCTAssertFalse(manager.isRecordingLocked)
    }

    func testToggleModeControlSpaceDuringDictationDoesNotLockSession() async {
        let manager = HotkeyManager()
        var lockRequests = 0

        manager.debugConfigure(trigger: .fn, mode: .toggle)
        manager.onRecordingLock = { lockRequests += 1 }

        // Start a toggle dictation session (trigger tapped and released)
        manager.debugSimulateTriggerDown()
        await flushCallbacks()
        manager.debugSimulateTriggerUp()
        await flushCallbacks()
        manager.syncRecordingState(isActive: true, isLocked: false)

        // Switching macOS input sources with Ctrl+Space via HID or keyEvent
        // during an active toggle dictation must NOT lock the dictation.
        manager.debugSimulateHIDControlDown()
        manager.debugSimulateHIDSpaceDown()
        await flushCallbacks()
        manager.debugSimulateHIDSpaceUp()
        manager.debugSimulateHIDControlUp()
        await flushCallbacks()

        manager.debugSimulateFlagsChanged(
            function: false, shift: false, control: true, option: false,
            keyCode: 59, deviceKeyCodes: [59]
        )
        manager.debugSimulateSpaceKeyDown()
        await flushCallbacks()
        manager.debugSimulateSpaceKeyUp()
        manager.debugSimulateFlagsChanged(
            function: false, shift: false, control: false, option: false,
            keyCode: 59, deviceKeyCodes: []
        )
        await flushCallbacks()

        XCTAssertFalse(manager.isRecordingLocked)
        XCTAssertEqual(lockRequests, 0)
    }

    func testRecoveryStoreUpdatesPromotedCaptureKindWithoutResurrectingClearedMarker() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("recovery-promo-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let store = RecoveryStore(rootURL: root)
        let id = UUID()
        let recovery = ActiveCaptureRecovery(
            id: id,
            kind: .dictation,
            startedAt: Date(),
            audioPath: root.appendingPathComponent("capture.caf").path,
            targetAppName: "Notes",
            targetBundleId: "com.apple.Notes",
            windowTitle: nil,
            browserURL: nil
        )
        let saved = await store.saveActiveCapture(recovery)
        XCTAssertTrue(saved)

        let updated = await store.updateActiveCaptureKind(id: id, kind: .memo)
        XCTAssertTrue(updated)

        guard case .loaded(let loaded) = await store.loadActiveCaptureResult() else {
            return XCTFail("Expected loaded recovery marker")
        }
        XCTAssertEqual(loaded.kind, .memo)

        await store.clearActiveCapture(id: id)
        let staleUpdate = await store.updateActiveCaptureKind(id: id, kind: .memo)
        XCTAssertFalse(staleUpdate)
        let postClear = await store.loadActiveCaptureResult()
        XCTAssertEqual(postClear, .missing)
    }

    private func flushCallbacks() async {
        for _ in 0..<6 {
            await Task.yield()
        }
    }
}

@MainActor
private final class MemoCommandChordClock {
    var onSleep: (() -> Void)?
    private var requestedDuration: Duration?
    private var elapsed: Duration = .zero
    private var continuation: CheckedContinuation<Void, Never>?

    func sleep(for duration: Duration) async {
        requestedDuration = duration
        await withCheckedContinuation { continuation in
            self.continuation = continuation
            onSleep?()
        }
    }

    func advance(by duration: Duration) {
        elapsed += duration
        guard let requestedDuration, elapsed >= requestedDuration else { return }
        let pending = continuation
        continuation = nil
        pending?.resume()
    }
}
