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
