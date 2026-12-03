import XCTest
@testable import Resonant

final class AmbientClipboardReaderTests: XCTestCase {
    // MARK: - Poll decisions

    func testFirstPollRecordsBaselineWithoutReadingContent() {
        let pasteboard = ScriptedPasteboard(changeCount: 41, text: "copied before launch")

        XCTAssertEqual(
            AmbientClipboardReader.poll(pasteboard.reading, since: nil),
            .baseline(changeCount: 41)
        )
        XCTAssertEqual(pasteboard.stringReads, 0)
    }

    func testUnchangedCountSkipsTheStringRead() {
        let pasteboard = ScriptedPasteboard(changeCount: 7, text: "same clipboard")

        XCTAssertNil(AmbientClipboardReader.poll(pasteboard.reading, since: 7))
        XCTAssertEqual(pasteboard.stringReads, 0)
    }

    func testChangedClipboardCapturesPlainText() {
        let pasteboard = ScriptedPasteboard(changeCount: 8, text: "meeting notes for Friday")

        XCTAssertEqual(
            AmbientClipboardReader.poll(pasteboard.reading, since: 7),
            .changed(changeCount: 8, text: "meeting notes for Friday")
        )
        XCTAssertEqual(pasteboard.stringReads, 1)
    }

    func testChangedClipboardAdvancesCountButDropsFilteredText() {
        let filtered = [
            "",
            ["sk", "live", "0123456789abcdefghijklmnop"].joined(separator: "_"),
            String(repeating: "word ", count: 401),
        ]
        for text in filtered {
            let pasteboard = ScriptedPasteboard(changeCount: 8, text: text)
            XCTAssertEqual(
                AmbientClipboardReader.poll(pasteboard.reading, since: 7),
                .changed(changeCount: 8, text: nil),
                "expected \(text.count) characters to be filtered"
            )
        }

        let multiline = ScriptedPasteboard(changeCount: 8, text: "first_line_without_spaces\nsecond")
        XCTAssertEqual(
            AmbientClipboardReader.poll(multiline.reading, since: 7),
            .changed(changeCount: 8, text: "first_line_without_spaces\nsecond")
        )
    }

    func testRaisedReadAdvancesOnlyWhenTheCountMoved() {
        let raisedAfterCount = ScriptedPasteboard(changeCount: 8, text: "ignored", raises: true)
        XCTAssertEqual(
            AmbientClipboardReader.poll(raisedAfterCount.reading, since: 7),
            .changed(changeCount: 8, text: nil)
        )

        // AppKit raised before the wrapper read the count, so it reports the
        // last count back and nothing is recorded.
        let raisedBeforeCount = ScriptedPasteboard(
            changeCount: 8,
            text: nil,
            raises: true,
            readStringChangeCount: 7
        )
        XCTAssertNil(AmbientClipboardReader.poll(raisedBeforeCount.reading, since: 7))
    }

    // MARK: - Queue and in-flight slot

    @MainActor
    func testReadFromTheMainActorRunsOffTheMainThread() async {
        let ranOnMainThread = ClipboardTestValue<Bool?>(nil)
        let reader = AmbientClipboardReader(pasteboard: AmbientClipboardReader.Pasteboard(
            changeCount: {
                ranOnMainThread.set(Thread.isMainThread)
                return 3
            },
            readString: { _ in (nil, 3, false) }
        ))

        let outcome = await reader.read(since: nil)

        XCTAssertEqual(outcome, .baseline(changeCount: 3))
        XCTAssertEqual(ranOnMainThread.value, false)
    }

    func testReadSkipsWhileAnEarlierReadIsInFlight() async {
        let entered = expectation(description: "first read is blocked in changeCount")
        let release = DispatchSemaphore(value: 0)
        let changeCountReads = ClipboardTestValue(0)
        let reader = AmbientClipboardReader(pasteboard: AmbientClipboardReader.Pasteboard(
            changeCount: {
                if changeCountReads.increment() == 1 {
                    entered.fulfill()
                    release.wait()
                }
                return 7
            },
            readString: { _ in
                XCTFail("a baseline or unchanged poll must not read the string")
                return (nil, 7, false)
            }
        ))

        let first = Task { await reader.read(since: nil) }
        await fulfillment(of: [entered], timeout: 5)

        let skipped = await reader.read(since: nil)
        XCTAssertNil(skipped)
        XCTAssertEqual(changeCountReads.value, 1, "a skipped tick must not queue a second read")

        release.signal()
        let firstOutcome = await first.value
        XCTAssertEqual(firstOutcome, .baseline(changeCount: 7))

        // The slot frees as soon as the stuck read returns.
        let next = await reader.read(since: 7)
        XCTAssertNil(next)
        XCTAssertEqual(changeCountReads.value, 2)
    }

    func testCancelledReadReturnsAtOnceAndKeepsTheSlotUntilTheStuckReadEnds() async {
        let entered = expectation(description: "read is blocked in changeCount")
        let release = DispatchSemaphore(value: 0)
        let changeCountReads = ClipboardTestValue(0)
        let queue = DispatchQueue(label: "AmbientClipboardReaderTests.cancellation")
        let reader = AmbientClipboardReader(
            pasteboard: AmbientClipboardReader.Pasteboard(
                changeCount: {
                    if changeCountReads.increment() == 1 {
                        entered.fulfill()
                        release.wait()
                    }
                    return 5
                },
                readString: { _ in (nil, 5, false) }
            ),
            queue: queue
        )

        let stuck = Task { await reader.read(since: nil) }
        await fulfillment(of: [entered], timeout: 5)
        stuck.cancel()
        let cancelledOutcome = await stuck.value
        XCTAssertNil(cancelledOutcome)

        let whileStuck = await reader.read(since: nil)
        XCTAssertNil(whileStuck)
        XCTAssertEqual(changeCountReads.value, 1)

        release.signal()
        queue.sync {}
        let afterRelease = await reader.read(since: nil)
        XCTAssertEqual(afterRelease, .baseline(changeCount: 5))
        XCTAssertEqual(changeCountReads.value, 2)
    }

    func testReadResultDistinguishesUnchangedFromBusyUnavailable() async {
        let entered = expectation(description: "first read is blocked")
        let release = DispatchSemaphore(value: 0)
        let queue = DispatchQueue(label: "AmbientClipboardReaderTests.pollResult")
        let reader = AmbientClipboardReader(
            pasteboard: AmbientClipboardReader.Pasteboard(
                changeCount: {
                    entered.fulfill()
                    release.wait()
                    return 7
                },
                readString: { _ in (nil, 7, false) }
            ),
            queue: queue
        )

        let first = Task { await reader.readResult(since: 7) }
        await fulfillment(of: [entered], timeout: 5)

        let busyResult = await reader.readResult(since: 7)
        XCTAssertEqual(busyResult, .unavailable)

        release.signal()
        let settledResult = await first.value
        XCTAssertEqual(settledResult, .unchanged)
    }

    func testClipboardPollBackoffScheduleAndReset() {
        var backoff = AmbientClipboardPollBackoff()
        XCTAssertTrue(backoff.shouldPollOnTick(hasBaseline: false))
        backoff.recordPollResult(didChange: false)

        // Step 2 -> skip 1 tick, poll on tick 2.
        XCTAssertFalse(backoff.shouldPollOnTick(hasBaseline: true))
        XCTAssertTrue(backoff.shouldPollOnTick(hasBaseline: true))
        backoff.recordPollResult(didChange: false)

        // Step 4 -> skip 3 ticks, poll on tick 4.
        XCTAssertFalse(backoff.shouldPollOnTick(hasBaseline: true))
        XCTAssertFalse(backoff.shouldPollOnTick(hasBaseline: true))
        XCTAssertFalse(backoff.shouldPollOnTick(hasBaseline: true))
        XCTAssertTrue(backoff.shouldPollOnTick(hasBaseline: true))
        backoff.recordPollResult(didChange: false)

        // Step 6 (cap) -> skip 5 ticks, poll on tick 6.
        for _ in 0..<5 {
            XCTAssertFalse(backoff.shouldPollOnTick(hasBaseline: true))
        }
        XCTAssertTrue(backoff.shouldPollOnTick(hasBaseline: true))

        // Clipboard change resets immediately to next-tick polling.
        backoff.recordPollResult(didChange: true)
        XCTAssertTrue(backoff.shouldPollOnTick(hasBaseline: true))
    }

    @MainActor
    func testLockedScreenSkipsClipboardReaderAndIdleBacksOff() async {
        let settings = SettingsManager.shared
        let prevAmbient = settings.ambientContextEnabled
        let prevMetadata = settings.contextMetadataEnabled
        let prevHipaa = settings.hipaaMode
        settings.ambientContextEnabled = true
        settings.contextMetadataEnabled = true
        settings.hipaaMode = false
        defer {
            settings.ambientContextEnabled = prevAmbient
            settings.contextMetadataEnabled = prevMetadata
            settings.hipaaMode = prevHipaa
        }

        let clipboardReads = ClipboardTestValue(0)
        let locked = ClipboardTestValue(true)
        let reader = AmbientClipboardReader(pasteboard: AmbientClipboardReader.Pasteboard(
            changeCount: {
                _ = clipboardReads.increment()
                return 10
            },
            readString: { _ in (nil, 10, false) }
        ))
        let supportRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AmbientBackoffTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: supportRoot) }

        let collector = AmbientContextCollector(
            contextExtractor: ContextExtractor(),
            dataStore: DataStore(storeURLOverride: supportRoot.appendingPathComponent("unused.store")),
            settingsManager: settings,
            activityStreamWriter: ActivityStreamWriter(supportRoot: supportRoot),
            clipboardReader: reader,
            pollSnapshotProvider: { _, _ in
                AmbientContextCollector.PollSnapshot(
                    isScreenLocked: locked.value,
                    windowTitle: "Editor",
                    browserURL: ""
                )
            }
        )
        collector.seedSnapshotKeyForTesting(
            bundleId: "com.example.editor",
            windowTitle: "Editor",
            browserURL: ""
        )

        // Locked screen never invokes clipboardReader.
        await collector.runPollTickForTesting()
        await collector.runPollTickForTesting()
        XCTAssertEqual(clipboardReads.value, 0)

        // Unlocked idle context polls baseline (1), skips 1, polls (2), skips 3, polls (3).
        locked.set(false)
        for _ in 0..<7 {
            await collector.runPollTickForTesting()
        }
        XCTAssertEqual(clipboardReads.value, 3)
    }

    @MainActor
    func testUnmatchedNotificationHintAndMismatchedPersistedKeyDoNotRepeatedlyResetBackoff() async {
        let settings = SettingsManager.shared
        let prevAmbient = settings.ambientContextEnabled
        let prevMetadata = settings.contextMetadataEnabled
        let prevHipaa = settings.hipaaMode
        settings.ambientContextEnabled = true
        settings.contextMetadataEnabled = true
        settings.hipaaMode = false
        defer {
            settings.ambientContextEnabled = prevAmbient
            settings.contextMetadataEnabled = prevMetadata
            settings.hipaaMode = prevHipaa
        }

        let clipboardReads = ClipboardTestValue(0)
        let reader = AmbientClipboardReader(pasteboard: AmbientClipboardReader.Pasteboard(
            changeCount: {
                _ = clipboardReads.increment()
                return 4
            },
            readString: { _ in (nil, 4, false) }
        ))
        let supportRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AmbientHintBackoffTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: supportRoot) }

        let collector = AmbientContextCollector(
            contextExtractor: ContextExtractor(),
            dataStore: DataStore(storeURLOverride: supportRoot.appendingPathComponent("unused.store")),
            settingsManager: settings,
            activityStreamWriter: ActivityStreamWriter(supportRoot: supportRoot),
            clipboardReader: reader,
            pollSnapshotProvider: { _, _ in
                AmbientContextCollector.PollSnapshot(
                    isScreenLocked: false,
                    windowTitle: "Live Tab",
                    browserURL: "https://example.com"
                )
            }
        )
        // Intentionally seed a different persisted key + an unmatched hint.
        // Backoff must reset only on recordNotificationHint/first poll, not on every tick.
        collector.seedSnapshotKeyForTesting(
            bundleId: "com.example.editor",
            windowTitle: "Different Title",
            browserURL: ""
        )
        collector.recordNotificationHint(.init(
            appName: "Slack",
            bundleId: "com.tinyspeck.slackmacgap",
            title: "Ping",
            body: nil,
            url: nil,
            receivedAt: Date()
        ))

        for _ in 0..<7 {
            await collector.runPollTickForTesting()
        }
        XCTAssertEqual(clipboardReads.value, 3)

        // New notification hint resets backoff once so the next tick polls right away.
        collector.recordNotificationHint(.init(
            appName: "Messages",
            bundleId: "com.apple.MobileSMS",
            title: "Ping 2",
            body: nil,
            url: nil,
            receivedAt: Date()
        ))
        await collector.runPollTickForTesting()
        XCTAssertEqual(clipboardReads.value, 4)
    }

    @MainActor
    func testUnavailableClipboardReadDoesNotAdvanceBackoff() async {
        let settings = SettingsManager.shared
        let prevAmbient = settings.ambientContextEnabled
        let prevMetadata = settings.contextMetadataEnabled
        let prevHipaa = settings.hipaaMode
        settings.ambientContextEnabled = true
        settings.contextMetadataEnabled = true
        settings.hipaaMode = false
        defer {
            settings.ambientContextEnabled = prevAmbient
            settings.contextMetadataEnabled = prevMetadata
            settings.hipaaMode = prevHipaa
        }

        let workerCalls = ClipboardTestValue(0)
        // Missing executable causes worker.pollResult(since:) to return .unavailable.
        let unavailableReader = AmbientClipboardReader(
            worker: AmbientClipboardWorker(executableURL: nil)
        )
        let supportRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("AmbientUnavailableBackoffTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: supportRoot) }

        let collector = AmbientContextCollector(
            contextExtractor: ContextExtractor(),
            dataStore: DataStore(storeURLOverride: supportRoot.appendingPathComponent("unused.store")),
            settingsManager: settings,
            activityStreamWriter: ActivityStreamWriter(supportRoot: supportRoot),
            clipboardReader: unavailableReader,
            pollSnapshotProvider: { _, _ in
                _ = workerCalls.increment()
                return AmbientContextCollector.PollSnapshot(
                    isScreenLocked: false,
                    windowTitle: "Editor",
                    browserURL: ""
                )
            }
        )

        await collector.runPollTickForTesting()
        await collector.runPollTickForTesting()
        XCTAssertEqual(workerCalls.value, 2)
    }
}

/// Scripted stand-in for the general pasteboard; it never touches AppKit.
private final class ScriptedPasteboard: @unchecked Sendable {
    private let changeCount: Int
    private let text: String?
    private let raises: Bool
    private let readStringChangeCount: Int?
    private let reads = ClipboardTestValue(0)

    init(changeCount: Int, text: String?, raises: Bool = false, readStringChangeCount: Int? = nil) {
        self.changeCount = changeCount
        self.text = text
        self.raises = raises
        self.readStringChangeCount = readStringChangeCount
    }

    var stringReads: Int { reads.value }

    var reading: AmbientClipboardReader.Pasteboard {
        AmbientClipboardReader.Pasteboard(
            changeCount: { [changeCount] in changeCount },
            readString: { [self] _ in
                _ = reads.increment()
                return (raises ? nil : text, readStringChangeCount ?? changeCount, raises)
            }
        )
    }
}

private final class ClipboardTestValue<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: Value

    init(_ value: Value) {
        storage = value
    }

    var value: Value {
        lock.withLock { storage }
    }

    func set(_ value: Value) {
        lock.withLock { storage = value }
    }
}

private extension ClipboardTestValue where Value == Int {
    func increment() -> Int {
        lock.withLock {
            storage += 1
            return storage
        }
    }
}
