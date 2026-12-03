import AppKit
import ApplicationServices
import XCTest
@testable import Resonant

@MainActor
final class LiveFieldStreamingTests: XCTestCase {

    // MARK: - Test Doubles

    private final class MockOverlayPresenter: LiveFieldOverlayPresenter {
        enum Event: Equatable {
            case begin
            case update(String)
            case markRefining
            case hide(animated: Bool)
            case teardown
        }

        var events: [Event] = []
        var latestVisibleText: String?

        func begin(pinnedDisplayId: @escaping @MainActor () -> Int?) {
            events.append(.begin)
            latestVisibleText = nil
        }

        func updateText(_ text: String) {
            events.append(.update(text))
            latestVisibleText = text
        }

        func markRefining() {
            events.append(.markRefining)
        }

        func hide(animated: Bool) {
            events.append(.hide(animated: animated))
            latestVisibleText = nil
        }

        func teardown() {
            events.append(.teardown)
        }
    }

    @MainActor
    private final class AsyncSleepGate {
        private var waiters: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []
        private var sleepSignalWaiters: [(id: UUID, targetCount: Int, continuation: CheckedContinuation<Bool, Never>)] = []
        private(set) var sleepEntries = 0

        var hasWaiter: Bool { !waiters.isEmpty }

        func wait() async {
            let id = UUID()
            sleepEntries += 1
            notifySleepSignalWaiters()
            await withTaskCancellationHandler {
                await withCheckedContinuation { continuation in
                    if Task.isCancelled {
                        continuation.resume()
                        return
                    }
                    waiters.append((id: id, continuation: continuation))
                }
            } onCancel: {
                Task { @MainActor [weak self] in
                    self?.resume(id: id)
                }
            }
        }

        @discardableResult
        func awaitSleepEntry(
            count: Int,
            timeout: Duration = .seconds(2),
            controller: LiveFieldStreamingController? = nil,
            file: StaticString = #filePath,
            line: UInt = #line
        ) async -> Bool {
            if sleepEntries >= count { return true }
            let waiterID = UUID()
            let entered = await withCheckedContinuation { continuation in
                sleepSignalWaiters.append((id: waiterID, targetCount: count, continuation: continuation))
                Task { @MainActor [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard let self else { return }
                    if let index = self.sleepSignalWaiters.firstIndex(where: { $0.id == waiterID }) {
                        let entry = self.sleepSignalWaiters.remove(at: index)
                        entry.continuation.resume(returning: false)
                    }
                }
            }
            if !entered {
                let tier = controller?.activeTierDescription ?? "unknown"
                XCTFail(
                    "Timed out waiting for sleep entry \(count) (observed \(sleepEntries), tier=\(tier))",
                    file: file,
                    line: line
                )
            }
            return entered
        }

        private func notifySleepSignalWaiters() {
            var remaining: [(id: UUID, targetCount: Int, continuation: CheckedContinuation<Bool, Never>)] = []
            for entry in sleepSignalWaiters {
                if sleepEntries >= entry.targetCount {
                    entry.continuation.resume(returning: true)
                } else {
                    remaining.append(entry)
                }
            }
            sleepSignalWaiters = remaining
        }

        func resume(id: UUID) {
            guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
            let waiter = waiters.remove(at: index)
            waiter.continuation.resume()
        }

        func resumeAll() {
            let current = waiters
            waiters.removeAll()
            for waiter in current {
                waiter.continuation.resume()
            }
        }
    }

    private func waitUntilSettled(
        _ controller: LiveFieldStreamingController,
        timeout: Duration = .seconds(2),
        file: StaticString = #filePath,
        line: UInt = #line
    ) async {
        let deadline = ContinuousClock.now + timeout
        while controller.hasPendingWriteForTesting {
            if ContinuousClock.now >= deadline {
                XCTFail(
                    "Timed out waiting for pending write to settle (tier=\(controller.activeTierDescription))",
                    file: file,
                    line: line
                )
                return
            }
            await Task.yield()
        }
    }

    private func waitUntil(
        timeout: Duration = .seconds(5),
        _ description: String,
        file: StaticString = #filePath,
        line: UInt = #line,
        _ condition: () -> Bool
    ) async {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for \(description)", file: file, line: line)
                return
            }
            try? await Task.sleep(for: .milliseconds(2))
        }
    }

    private final class SimulatedAXField {
        var value: String
        var selectedRange: CFRange
        var frontmostPID: pid_t
        let windowElement: AXUIElement
        let fieldElement: AXUIElement
        var focusedWindowElement: AXUIElement
        var focusedFieldElement: AXUIElement
        var setRangeCalls: [CFRange] = []
        var setTextCalls: [String] = []
        var ignoreWrites = false
        var ignoreDeletes = false
        var ignoreRangeChanges = false
        var trimLeadingWhitespace = false
        var asyncFlushMode = false
        var transientUnreadableValue = false
        var documentURL: String? = nil
        private var pendingVisibleValue: String?

        init(
            value: String,
            cursorLocation: Int,
            pid: pid_t = 4242,
            windowID: pid_t = 1001,
            fieldID: pid_t = 2001
        ) {
            self.value = value
            self.selectedRange = CFRange(location: cursorLocation, length: 0)
            self.frontmostPID = pid
            let window = AXUIElementCreateApplication(windowID)
            let field = AXUIElementCreateApplication(fieldID)
            self.windowElement = window
            self.fieldElement = field
            self.focusedWindowElement = window
            self.focusedFieldElement = field
        }

        func flushAsyncWrite() {
            if let pending = pendingVisibleValue {
                value = pending
                pendingVisibleValue = nil
            }
        }

        func makeBridge(onSleep: (@MainActor (Duration) async -> Void)? = nil) -> LiveFieldAXBridge {
            LiveFieldAXBridge(
                frontmostPID: { [weak self] in
                    self?.frontmostPID
                },
                focusedWindow: { [weak self] _ in
                    self?.focusedWindowElement
                },
                focusedElement: { [weak self] _ in
                    self?.focusedFieldElement
                },
                documentURL: { [weak self] _ in
                    self?.documentURL
                },
                readValue: { [weak self] _ in
                    guard let self, !self.transientUnreadableValue else { return nil }
                    return self.value
                },
                readSelectedRange: { [weak self] _ in
                    self?.selectedRange
                },
                setSelectedRange: { [weak self] _, range in
                    guard let self else { return false }
                    self.setRangeCalls.append(range)
                    if self.ignoreRangeChanges {
                        return true
                    }
                    let ns = (self.pendingVisibleValue ?? self.value) as NSString
                    guard range.location >= 0,
                          range.length >= 0,
                          range.location + range.length <= ns.length else {
                        return false
                    }
                    self.selectedRange = range
                    return true
                },
                setSelectedText: { [weak self] _, text in
                    guard let self else { return false }
                    self.setTextCalls.append(text)
                    if self.ignoreWrites || (self.ignoreDeletes && text.isEmpty) {
                        return true
                    }
                    let current = self.pendingVisibleValue ?? self.value
                    let ns = current as NSString
                    let range = NSRange(location: self.selectedRange.location, length: self.selectedRange.length)
                    let inserted = self.trimLeadingWhitespace
                        ? String(text.drop(while: { $0 == " " }))
                        : text
                    let updated = ns.replacingCharacters(in: range, with: inserted)
                    self.selectedRange = CFRange(location: range.location + (inserted as NSString).length, length: 0)
                    if self.asyncFlushMode {
                        self.pendingVisibleValue = updated
                    } else {
                        self.value = updated
                    }
                    return true
                },
                sleep: { duration in
                    if let onSleep {
                        await onSleep(duration)
                    }
                }
            )
        }
    }

    private func makeContext(
        for field: SimulatedAXField? = nil,
        baselineValue: String,
        anchorLocation: Int,
        pid: pid_t = 4242,
        bundleID: String = "com.apple.Notes",
        browserURL: String? = nil,
        deliveryMode: PasteDeliveryMode = .automatic,
        isSingleLine: Bool = false,
        lastDelivery: SmartInsertionSpacing.LastDelivery? = nil
    ) -> PasteManager.LiveStreamingAXContext {
        let element = field?.fieldElement ?? AXUIElementCreateSystemWide()
        let selectedRange = CFRange(location: anchorLocation, length: 0)
        let snapshot = PasteManager.TextInputSnapshot(
            element: element,
            value: baselineValue,
            selectedRange: selectedRange,
            targetFingerprint: nil,
            elementIdentity: nil
        )
        let ns = baselineValue as NSString
        let prefix = anchorLocation > 0 ? ns.substring(to: anchorLocation) : nil
        let target = SmartInsertionSpacing.Target(bundleID: bundleID, windowTitle: nil, browserURL: browserURL)
        let cursorContext = SmartInsertionSpacing.cursorContext(
            textBeforeCursor: prefix,
            lastDelivery: lastDelivery,
            target: target,
            autoPunctuationEnabled: true
        )
        let resolvedPID = field?.frontmostPID ?? pid
        let deliveryTarget = PasteManager.DeliveryTarget(
            application: nil,
            window: field?.windowElement,
            field: field?.fieldElement,
            focus: .editable,
            windowTitle: nil,
            browserURL: browserURL
        )
        return PasteManager.LiveStreamingAXContext(
            element: element,
            targetProcessIdentifier: resolvedPID,
            bundleID: bundleID,
            windowTitle: nil,
            browserURL: browserURL,
            deliveryMode: deliveryMode,
            deliveryTarget: deliveryTarget,
            baselineSnapshot: snapshot,
            anchorUTF16Location: anchorLocation,
            baselineValue: baselineValue,
            isSingleLine: isSingleLine,
            smartSpacingContext: cursorContext
        )
    }

    private func makeIsolatedPasteManager() -> (PasteManager, NSPasteboard) {
        let pasteboard = NSPasteboard.withUniqueName()
        let manager = PasteManager(pasteboard: pasteboard, recoveryClipboardHoldDuration: .seconds(1))
        return (manager, pasteboard)
    }

    // MARK: - LiveFieldTextDiff Tests

    func testTextDiffReturnsNilWhenUnchanged() {
        XCTAssertNil(LiveFieldTextDiff.diff(from: "hello world", to: "hello world"))
    }

    func testTextDiffComputesMinimalAppendAndMiddleRevision() {
        let appendEdit = LiveFieldTextDiff.diff(from: "Hello", to: "Hello world")
        XCTAssertEqual(
            appendEdit,
            LiveFieldTextDiff.Edit(replaceUTF16Range: NSRange(location: 5, length: 0), replacement: " world")
        )

        let middleFrom = "Meet Sarah at three tomorrow"
        let middleTo = "Meet Sara at 3:00 tomorrow"
        let middleEdit = LiveFieldTextDiff.diff(from: middleFrom, to: middleTo)
        XCTAssertEqual(
            middleEdit,
            LiveFieldTextDiff.Edit(replaceUTF16Range: NSRange(location: 9, length: 10), replacement: " at 3:00")
        )
        XCTAssertEqual(
            (middleFrom as NSString).replacingCharacters(in: middleEdit!.replaceUTF16Range, with: middleEdit!.replacement),
            middleTo
        )
    }

    func testTextDiffPreservesUTF16SurrogatePairs() {
        // Both emoji share high surrogate 0xD83D; diff must never split inside a surrogate pair.
        let previous = "Hi 😀!"
        let next = "Hi 😎!"
        let edit = LiveFieldTextDiff.diff(from: previous, to: next)
        XCTAssertEqual(
            edit,
            LiveFieldTextDiff.Edit(replaceUTF16Range: NSRange(location: 3, length: 2), replacement: "😎")
        )

        let replaced = (previous as NSString).replacingCharacters(
            in: edit!.replaceUTF16Range,
            with: edit!.replacement
        )
        XCTAssertEqual(replaced, next)
    }

    // MARK: - LiveFieldSpanAnchor Tests

    func testSpanAnchorDetectsSurroundingAndInternalUserEdits() {
        let anchor = LiveFieldSpanAnchor(baselineValue: "Prefix  Suffix", anchorUTF16Location: 7)
        XCTAssertTrue(anchor.verifyIntact(fieldValue: "Prefix live words Suffix", expectedStreamedText: "live words"))
        XCTAssertFalse(anchor.verifyIntact(fieldValue: "Edited live words Suffix", expectedStreamedText: "live words"))
        XCTAssertFalse(anchor.verifyIntact(fieldValue: "Prefix live words Tail!", expectedStreamedText: "live words"))
        XCTAssertFalse(anchor.verifyIntact(fieldValue: "Prefix live x words Suffix", expectedStreamedText: "live words"))
        XCTAssertFalse(anchor.verifyIntact(fieldValue: "Prefix live Suffix", expectedStreamedText: "live words"))
    }

    // MARK: - Tier 1 In-Field Streaming Tests

    func testTier1StreamsIncrementallyRevisesInPlaceAndSwapsPolishedText() async throws {
        let field = SimulatedAXField(value: "Intro  end", cursorLocation: 6)
        let overlay = MockOverlayPresenter()
        let controller = LiveFieldStreamingController(overlay: overlay, axBridge: field.makeBridge())
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let dictationID = UUID().uuidString
        let context = makeContext(for: field, baselineValue: field.value, anchorLocation: 6)
        controller.beginSession(
            dictationID: dictationID,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: context
        )
        XCTAssertEqual(controller.activeTierDescription, "in_field")

        controller.applyPartial("Meet Sarah at", dictationID: dictationID, pasteManager: pasteManager)
        XCTAssertEqual(field.value, "Intro Meet Sarah at end")

        controller.applyPartial("Meet Sara at three", dictationID: dictationID, pasteManager: pasteManager)
        XCTAssertEqual(field.value, "Intro Meet Sara at three end")
        // Verify revision edited only the changed span rather than rewriting the whole field.
        XCTAssertEqual(field.setTextCalls.last, " at three")

        let commit = await controller.commitFinalText(
            dictationID: dictationID,
            deliveryText: "Meet Sara at 3:00.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: true,
            pasteManager: pasteManager
        )

        guard case .deliveredInField(let outcome) = commit else {
            return XCTFail("Expected in-field delivery, got \(commit)")
        }
        XCTAssertTrue(outcome.delivered)
        XCTAssertEqual(outcome.verification, .verified)
        XCTAssertEqual(outcome.effectiveInsertedText, "Meet Sara at 3:00.")
        XCTAssertEqual(field.value, "Intro Meet Sara at 3:00. end")
        XCTAssertEqual(field.selectedRange.location, 6 + ("Meet Sara at 3:00." as NSString).length)

        // Confirm pre-stream baseline snapshot preserves CorrectionObserver UTF-16 anchor compatibility.
        let anchored = try XCTUnwrap(PasteManager.makeUTF16InsertionAnchor(
            baselineValue: context.baselineSnapshot.value,
            selectedRange: context.baselineSnapshot.selectedRange.map { SelectionRange(location: $0.location, length: $0.length) },
            postDeliveryValue: field.value
        ))
        XCTAssertEqual(anchored.targetObservedInsertedText, "Meet Sara at 3:00.")
        XCTAssertTrue(anchored.anchor.hasClosedBoundaries)
    }

    func testTier1IdenticalFinalTextSkipsRedundantAXWrites() async {
        let field = SimulatedAXField(value: "", cursorLocation: 0)
        let overlay = MockOverlayPresenter()
        let controller = LiveFieldStreamingController(overlay: overlay, axBridge: field.makeBridge())
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let dictationID = UUID().uuidString
        controller.beginSession(
            dictationID: dictationID,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field, baselineValue: "", anchorLocation: 0)
        )

        controller.applyPartial("Hello world.", dictationID: dictationID, pasteManager: pasteManager)
        let writeCountAfterStream = field.setTextCalls.count
        XCTAssertEqual(writeCountAfterStream, 1)

        let commit = await controller.commitFinalText(
            dictationID: dictationID,
            deliveryText: "Hello world.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .deliveredInField = commit else {
            return XCTFail("Expected in-field delivery")
        }
        XCTAssertEqual(field.setTextCalls.count, writeCountAfterStream)
    }

    func testTier1SilentIgnoreProbeDowngradesToOverlayAndRecordsStrategy() async {
        let field = SimulatedAXField(value: "Draft", cursorLocation: 5)
        field.ignoreWrites = true
        let overlay = MockOverlayPresenter()
        let controller = LiveFieldStreamingController(
            overlay: overlay,
            axBridge: field.makeBridge(),
            firstWriteProbeDelay: .milliseconds(10)
        )
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let dictationID = UUID().uuidString
        let bundleID = "com.example.SilentWebEditor"
        controller.beginSession(
            dictationID: dictationID,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field, baselineValue: "Draft", anchorLocation: 5, bundleID: bundleID)
        )

        controller.applyPartial("hello", dictationID: dictationID, pasteManager: pasteManager)
        controller.applyPartial("hello world", dictationID: dictationID, pasteManager: pasteManager)

        await waitUntil("overlay downgrade to show latest partial") {
            controller.activeTierDescription == "cursor_overlay" && overlay.latestVisibleText == "hello world"
        }
        await waitUntilSettled(controller)
        XCTAssertEqual(controller.activeTierDescription, "cursor_overlay")
        XCTAssertEqual(overlay.latestVisibleText, "hello world")
        XCTAssertEqual(field.value, "Draft")

        let commit = await controller.commitFinalText(
            dictationID: dictationID,
            deliveryText: "Hello world.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .fallthroughToStandardDelivery = commit else {
            return XCTFail("Downgraded overlay session should fall through to standard single-shot paste")
        }
    }

    func testTier1AsyncWKWebViewReadbackStaysInFieldAcrossMultiplePartialsAndCommits() async {
        let field = SimulatedAXField(value: "", cursorLocation: 0)
        field.asyncFlushMode = true
        let overlay = MockOverlayPresenter()
        let controller = LiveFieldStreamingController(
            overlay: overlay,
            axBridge: field.makeBridge(onSleep: { duration in
                try? await Task.sleep(for: duration)
                field.flushAsyncWrite()
            }),
            firstWriteProbeDelay: .milliseconds(10),
            asyncWriteSettleDelay: .milliseconds(10)
        )
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let dictationID = UUID().uuidString
        controller.beginSession(
            dictationID: dictationID,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field, baselineValue: "", anchorLocation: 0, bundleID: "com.conductor.app")
        )

        controller.applyPartial("first", dictationID: dictationID, pasteManager: pasteManager)
        controller.applyPartial("first second", dictationID: dictationID, pasteManager: pasteManager)

        await waitUntil("async field write of \"First second\"") {
            field.value == "First second" && !controller.hasPendingWriteForTesting
        }
        await waitUntilSettled(controller)
        XCTAssertEqual(controller.activeTierDescription, "in_field")
        XCTAssertEqual(field.value, "First second")

        controller.applyPartial("first second third", dictationID: dictationID, pasteManager: pasteManager)
        await waitUntil("async field write of \"First second third\"") {
            field.value == "First second third" && !controller.hasPendingWriteForTesting
        }
        await waitUntilSettled(controller)
        XCTAssertEqual(controller.activeTierDescription, "in_field")
        XCTAssertEqual(field.value, "First second third")

        let commit = await controller.commitFinalText(
            dictationID: dictationID,
            deliveryText: "First, second, third.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .deliveredInField(let outcome) = commit else {
            return XCTFail("Expected async WKWebView field to complete in-field, got \(commit)")
        }
        XCTAssertTrue(outcome.delivered)
        XCTAssertEqual(field.value, "First, second, third.")
    }

    func testTier1UserEditMidStreamDetachesAndOffersRecoveryCopyWithoutDoublePaste() async {
        let field = SimulatedAXField(value: "Header\n", cursorLocation: 7)
        let overlay = MockOverlayPresenter()
        let controller = LiveFieldStreamingController(overlay: overlay, axBridge: field.makeBridge())
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let dictationID = UUID().uuidString
        controller.beginSession(
            dictationID: dictationID,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field, baselineValue: "Header\n", anchorLocation: 7)
        )

        controller.applyPartial("Testing one", dictationID: dictationID, pasteManager: pasteManager)
        XCTAssertEqual(field.value, "Header\nTesting one")

        // User edits text manually while dictating.
        field.value = "Header\nTesting one [manual edit]"
        controller.applyPartial("Testing one two", dictationID: dictationID, pasteManager: pasteManager)

        XCTAssertEqual(controller.activeTierDescription, "detached")
        XCTAssertEqual(field.value, "Header\nTesting one [manual edit]")

        let commit = await controller.commitFinalText(
            dictationID: dictationID,
            deliveryText: "Testing one two.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .abortedAfterPartialInFieldWrite(let outcome) = commit else {
            return XCTFail("Expected partial recovery outcome after user edit, got \(commit)")
        }
        XCTAssertFalse(outcome.delivered)
        XCTAssertTrue(outcome.partiallyDelivered)
        XCTAssertTrue(outcome.copiedToClipboard)
        XCTAssertEqual(pasteboard.string(forType: .string), "Testing one two.")
        XCTAssertEqual(field.value, "Header\nTesting one [manual edit]")
    }

    func testTier1FocusChangeBeforeAnyWriteDowngradesToOverlay() {
        let field = SimulatedAXField(value: "Note", cursorLocation: 4, pid: 4242)
        let overlay = MockOverlayPresenter()
        let controller = LiveFieldStreamingController(overlay: overlay, axBridge: field.makeBridge())
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let dictationID = UUID().uuidString
        controller.beginSession(
            dictationID: dictationID,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field, baselineValue: "Note", anchorLocation: 4, pid: 4242)
        )

        field.frontmostPID = 9999
        controller.applyPartial("switching apps", dictationID: dictationID, pasteManager: pasteManager)

        XCTAssertEqual(controller.activeTierDescription, "cursor_overlay")
        XCTAssertEqual(overlay.latestVisibleText, "switching apps")
        XCTAssertEqual(field.value, "Note")
    }

    func testTier1CancelRevertsProvisionalSpanAndRestoresCaret() {
        let field = SimulatedAXField(value: "Before  After", cursorLocation: 7)
        let overlay = MockOverlayPresenter()
        let controller = LiveFieldStreamingController(overlay: overlay, axBridge: field.makeBridge())
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let dictationID = UUID().uuidString
        controller.beginSession(
            dictationID: dictationID,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field, baselineValue: "Before  After", anchorLocation: 7)
        )

        controller.applyPartial("temporary words", dictationID: dictationID, pasteManager: pasteManager)
        XCTAssertEqual(field.value, "Before temporary words After")

        controller.cancelSession(dictationID: dictationID)
        XCTAssertEqual(controller.activeTierDescription, "idle")
        XCTAssertEqual(field.value, "Before  After")
        XCTAssertEqual(field.selectedRange.location, 7)
        XCTAssertEqual(field.selectedRange.length, 0)
    }

    func testTier1MarkdownLinksRevertProvisionalSpanAndFallThrough() async {
        let field = SimulatedAXField(value: "", cursorLocation: 0)
        let overlay = MockOverlayPresenter()
        let controller = LiveFieldStreamingController(overlay: overlay, axBridge: field.makeBridge())
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let dictationID = UUID().uuidString
        controller.beginSession(
            dictationID: dictationID,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field, baselineValue: "", anchorLocation: 0)
        )

        controller.applyPartial("Open docs", dictationID: dictationID, pasteManager: pasteManager)
        XCTAssertEqual(field.value, "Open docs")

        let commit = await controller.commitFinalText(
            dictationID: dictationID,
            deliveryText: "[Open docs](https://example.com)",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .fallthroughToStandardDelivery = commit else {
            return XCTFail("Markdown link delivery should revert provisional plain text and fall through")
        }
        XCTAssertEqual(field.value, "")
    }

    func testTier1ShortUtteranceWithNoPartialsFallsThroughCleanly() async {
        let field = SimulatedAXField(value: "", cursorLocation: 0)
        let overlay = MockOverlayPresenter()
        let controller = LiveFieldStreamingController(overlay: overlay, axBridge: field.makeBridge())
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let dictationID = UUID().uuidString
        controller.beginSession(
            dictationID: dictationID,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field, baselineValue: "", anchorLocation: 0)
        )

        let commit = await controller.commitFinalText(
            dictationID: dictationID,
            deliveryText: "Yes.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .fallthroughToStandardDelivery = commit else {
            return XCTFail("Zero-partial capture should delegate single-shot delivery to PasteManager")
        }
        XCTAssertEqual(field.setTextCalls, [])
    }

    func testTier1AppliesSingleLineFlatteningAndContinuationSpacing() async {
        let field = SimulatedAXField(value: "Hello world", cursorLocation: 11)
        let overlay = MockOverlayPresenter()
        let controller = LiveFieldStreamingController(overlay: overlay, axBridge: field.makeBridge())
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let priorDelivery = SmartInsertionSpacing.LastDelivery(
            deliveredText: "Hello world",
            target: SmartInsertionSpacing.Target(bundleID: "com.apple.Notes", windowTitle: nil, browserURL: nil)
        )
        let dictationID = UUID().uuidString
        controller.beginSession(
            dictationID: dictationID,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(
                for: field,
                baselineValue: field.value,
                anchorLocation: 11,
                isSingleLine: true,
                lastDelivery: priorDelivery
            )
        )

        controller.applyPartial("And\nnow\nthis", dictationID: dictationID, pasteManager: pasteManager)
        XCTAssertEqual(field.value, "Hello world and now this")

        let commit = await controller.commitFinalText(
            dictationID: dictationID,
            deliveryText: "And\nnow this.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: true,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .deliveredInField(let outcome) = commit else {
            return XCTFail("Expected in-field delivery, got \(commit)")
        }
        XCTAssertEqual(field.value, "Hello world and now this.")
        XCTAssertEqual(outcome.effectiveInsertedText, " and now this.")
        XCTAssertEqual(pasteboard.string(forType: .string), " and now this.")
    }

    func testTier1SelectionTransformDowngradesAndRevertsProvisionalSpan() {
        let field = SimulatedAXField(value: "Base ", cursorLocation: 5)
        let overlay = MockOverlayPresenter()
        let controller = LiveFieldStreamingController(overlay: overlay, axBridge: field.makeBridge())
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let dictationID = UUID().uuidString
        controller.beginSession(
            dictationID: dictationID,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field, baselineValue: "Base ", anchorLocation: 5)
        )

        controller.applyPartial("make shorter", dictationID: dictationID, pasteManager: pasteManager)
        XCTAssertEqual(field.value, "Base make shorter")

        controller.downgradeToOverlayForSelectionTransform(dictationID: dictationID)
        XCTAssertEqual(controller.activeTierDescription, "cursor_overlay")
        XCTAssertEqual(field.value, "Base ")
        XCTAssertEqual(overlay.latestVisibleText, "make shorter")
    }

    // MARK: - Adversarial Safety & Concurrency Regression Tests

    func testSameAppFocusSwitchBetweenTwoFieldsStopsWritesAndBlocksAutoSendReturn() async {
        // 1. Mid-stream focus switch between two fields sharing one PID.
        let fieldA = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2001)
        let fieldB = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2002)
        let overlay = MockOverlayPresenter()
        let controller = LiveFieldStreamingController(overlay: overlay, axBridge: fieldA.makeBridge())
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let id1 = UUID().uuidString
        controller.beginSession(
            dictationID: id1,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldA, baselineValue: "", anchorLocation: 0)
        )
        controller.applyPartial("Message for A", dictationID: id1, pasteManager: pasteManager)
        XCTAssertEqual(fieldA.value, "Message for A")

        fieldA.focusedFieldElement = fieldB.fieldElement
        controller.applyPartial("Message for B", dictationID: id1, pasteManager: pasteManager)
        XCTAssertEqual(controller.activeTierDescription, "detached")
        XCTAssertEqual(fieldA.value, "Message for A")

        // 2. Stop-time target switch before final AX mutation or auto-send.
        let fieldC = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2001)
        let controller2 = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: fieldC.makeBridge())
        var postReturnCount = 0
        pasteManager.syntheticInputHooks = .init(
            targetIsCurrent: { _ in true },
            isSecureInputActive: { false },
            blockingModifierFlags: { [] },
            sleep: { _ in },
            postPasteShortcut: { true },
            postReturnKey: {
                postReturnCount += 1
                return true
            }
        )
        let id2 = UUID().uuidString
        controller2.beginSession(
            dictationID: id2,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldC, baselineValue: "", anchorLocation: 0)
        )
        controller2.applyPartial("Draft A", dictationID: id2, pasteManager: pasteManager)

        let switchedStopTarget = PasteManager.DeliveryTarget(
            application: nil,
            window: fieldB.windowElement,
            field: fieldB.fieldElement,
            focus: .editable,
            windowTitle: nil,
            browserURL: nil
        )
        let stopSwitchCommit = await controller2.commitFinalText(
            dictationID: id2,
            deliveryText: "Draft A final.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            stopDeliveryTarget: switchedStopTarget,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: true,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .abortedAfterPartialInFieldWrite = stopSwitchCommit else {
            return XCTFail("Expected abort when stop target points to a different field, got \(stopSwitchCommit)")
        }
        XCTAssertEqual(fieldC.value, "Draft A")
        XCTAssertEqual(postReturnCount, 0)

        // 3. Focus switches during the auto-send delay after final text landed in fieldD.
        let fieldD = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2001)
        let controller3 = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: fieldD.makeBridge())
        pasteManager.syntheticInputHooks = .init(
            targetIsCurrent: { _ in true },
            isSecureInputActive: { false },
            blockingModifierFlags: { [] },
            sleep: { _ in
                fieldD.focusedFieldElement = fieldB.fieldElement
            },
            postPasteShortcut: { true },
            postReturnKey: {
                postReturnCount += 1
                return true
            }
        )
        let id3 = UUID().uuidString
        controller3.beginSession(
            dictationID: id3,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldD, baselineValue: "", anchorLocation: 0)
        )
        controller3.applyPartial("Send this", dictationID: id3, pasteManager: pasteManager)

        let sameTarget = PasteManager.DeliveryTarget(
            application: nil,
            window: fieldD.windowElement,
            field: fieldD.fieldElement,
            focus: .editable,
            windowTitle: nil,
            browserURL: nil
        )
        let delaySwitchCommit = await controller3.commitFinalText(
            dictationID: id3,
            deliveryText: "Send this.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            stopDeliveryTarget: sameTarget,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: true,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .deliveredInField(let outcome) = delaySwitchCommit else {
            return XCTFail("Expected in-field delivery with blocked Return, got \(delaySwitchCommit)")
        }
        XCTAssertTrue(outcome.delivered)
        XCTAssertFalse(outcome.sent)
        XCTAssertEqual(postReturnCount, 0)
        XCTAssertEqual(pasteManager.lastDeliveryFailure, .destinationChanged)
        XCTAssertTrue(outcome.copiedToClipboard)
        XCTAssertEqual(pasteboard.string(forType: .string), "Send this.")
    }

    func testUnverifiedAXSelectionRangePreventsWriteAndRollbackMutation() async {
        // A. Partial revision when setSelectedRange lies about moving selection.
        let field = SimulatedAXField(value: "Prefix ", cursorLocation: 7)
        let controller = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: field.makeBridge())
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let id1 = UUID().uuidString
        controller.beginSession(
            dictationID: id1,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field, baselineValue: "Prefix ", anchorLocation: 7)
        )
        controller.applyPartial("Hello world", dictationID: id1, pasteManager: pasteManager)
        XCTAssertEqual(field.value, "Prefix Hello world")

        field.ignoreRangeChanges = true
        controller.applyPartial("Hi world", dictationID: id1, pasteManager: pasteManager)
        XCTAssertEqual(controller.activeTierDescription, "detached")
        XCTAssertEqual(field.setTextCalls, ["Hello world"])
        XCTAssertEqual(field.value, "Prefix Hello world")

        // B. Rollback when setSelectedRange returns true without selecting the span.
        let field2 = SimulatedAXField(value: "Base ", cursorLocation: 5)
        let controller2 = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: field2.makeBridge())
        let id2 = UUID().uuidString
        controller2.beginSession(
            dictationID: id2,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field2, baselineValue: "Base ", anchorLocation: 5)
        )
        controller2.applyPartial("words", dictationID: id2, pasteManager: pasteManager)
        field2.ignoreRangeChanges = true
        let rollbackCommit = await controller2.commitFinalText(
            dictationID: id2,
            deliveryText: "[words](https://example.com)",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .abortedAfterPartialInFieldWrite = rollbackCommit else {
            return XCTFail("Expected partial recovery when rollback range could not be verified, got \(rollbackCommit)")
        }
        XCTAssertEqual(field2.value, "Base words")
        XCTAssertEqual(field2.setTextCalls, ["words"])

        // C. User moves caret before next partial: detach before touching selection.
        let field3 = SimulatedAXField(value: "Base ", cursorLocation: 5)
        let controller3 = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: field3.makeBridge())
        let id3 = UUID().uuidString
        controller3.beginSession(
            dictationID: id3,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field3, baselineValue: "Base ", anchorLocation: 5)
        )
        controller3.applyPartial("one", dictationID: id3, pasteManager: pasteManager)
        let rangeCallsBeforeMove = field3.setRangeCalls.count
        field3.selectedRange = CFRange(location: 0, length: 0)
        controller3.applyPartial("one two", dictationID: id3, pasteManager: pasteManager)
        XCTAssertEqual(controller3.activeTierDescription, "detached")
        XCTAssertEqual(field3.setRangeCalls.count, rangeCallsBeforeMove)
        XCTAssertEqual(field3.value, "Base one")
    }

    func testCommitDuringFirstWriteProbeWaitsForFlushAndPreventsDoublePasteOnWhitespaceNormalization() async {
        // A. Commit arrives before async first-write probe has flushed.
        let gate = AsyncSleepGate()
        let field = SimulatedAXField(value: "", cursorLocation: 0)
        field.asyncFlushMode = true
        let controller = LiveFieldStreamingController(
            overlay: MockOverlayPresenter(),
            axBridge: field.makeBridge(onSleep: { _ in await gate.wait() }),
            firstWriteProbeDelay: .milliseconds(50),
            asyncWriteSettleDelay: .milliseconds(50)
        )
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let id1 = UUID().uuidString
        controller.beginSession(
            dictationID: id1,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field, baselineValue: "", anchorLocation: 0)
        )
        controller.applyPartial("First", dictationID: id1, pasteManager: pasteManager)
        await gate.awaitSleepEntry(count: 1)

        let commitTask = Task {
            await controller.commitFinalText(
                dictationID: id1,
                deliveryText: "First.",
                targetApplication: nil,
                windowTitle: nil,
                browserURL: nil,
                isSelectionTransform: false,
                copyToClipboard: false,
                autoPaste: true,
                autoSend: false,
                captureReceipt: false,
                pasteManager: pasteManager
            )
        }
        await gate.awaitSleepEntry(count: 2)
        field.flushAsyncWrite()
        gate.resumeAll()
        await gate.awaitSleepEntry(count: 3)
        field.flushAsyncWrite()
        gate.resumeAll()

        let commit = await commitTask.value
        guard case .deliveredInField = commit else {
            return XCTFail("Expected stop-during-probe to wait for flush and finish in-field, got \(commit)")
        }
        XCTAssertEqual(field.value, "First.")

        // B. Target normalizes leading space injected by smart spacing: commit must never fall through.
        let field2 = SimulatedAXField(value: "Base", cursorLocation: 4)
        field2.trimLeadingWhitespace = true
        let priorDelivery = SmartInsertionSpacing.LastDelivery(
            deliveredText: "Base",
            target: SmartInsertionSpacing.Target(bundleID: "com.apple.Notes", windowTitle: nil, browserURL: nil)
        )
        let controller2 = LiveFieldStreamingController(
            overlay: MockOverlayPresenter(),
            axBridge: field2.makeBridge(),
            firstWriteProbeDelay: .milliseconds(5)
        )
        let id2 = UUID().uuidString
        controller2.beginSession(
            dictationID: id2,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(
                for: field2,
                baselineValue: "Base",
                anchorLocation: 4,
                lastDelivery: priorDelivery
            )
        )
        controller2.applyPartial("hello", dictationID: id2, pasteManager: pasteManager)
        XCTAssertEqual(field2.value, "Basehello")

        let commit2 = await controller2.commitFinalText(
            dictationID: id2,
            deliveryText: "hello.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .abortedAfterPartialInFieldWrite(let recovery) = commit2 else {
            return XCTFail("Normalized partial write must not fall through to double-paste, got \(commit2)")
        }
        XCTAssertTrue(recovery.partiallyDelivered)
        XCTAssertTrue(recovery.copiedToClipboard)
    }

    func testRollbackFailuresRetainRecoveryOwnershipAndCancelCleansPendingAsyncWrite() async {
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        // A. Acknowledged-but-ignored deletion on Markdown fallback must return partial recovery.
        let fieldA = SimulatedAXField(value: "", cursorLocation: 0)
        let controllerA = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: fieldA.makeBridge())
        let idA = UUID().uuidString
        controllerA.beginSession(
            dictationID: idA,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldA, baselineValue: "", anchorLocation: 0)
        )
        controllerA.applyPartial("Open docs", dictationID: idA, pasteManager: pasteManager)
        fieldA.ignoreDeletes = true
        let markdownCommit = await controllerA.commitFinalText(
            dictationID: idA,
            deliveryText: "[Open docs](https://example.com)",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .abortedAfterPartialInFieldWrite = markdownCommit else {
            return XCTFail("Ignored rollback deletion must abort for recovery, got \(markdownCommit)")
        }

        // B. Ignored deletion on selection-transform downgrade must detach instead of overlay.
        let fieldB = SimulatedAXField(value: "Base ", cursorLocation: 5)
        let overlayB = MockOverlayPresenter()
        let controllerB = LiveFieldStreamingController(overlay: overlayB, axBridge: fieldB.makeBridge())
        let idB = UUID().uuidString
        controllerB.beginSession(
            dictationID: idB,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldB, baselineValue: "Base ", anchorLocation: 5)
        )
        controllerB.applyPartial("text", dictationID: idB, pasteManager: pasteManager)
        fieldB.ignoreDeletes = true
        controllerB.downgradeToOverlayForSelectionTransform(dictationID: idB)
        XCTAssertEqual(controllerB.activeTierDescription, "detached")
        XCTAssertEqual(overlayB.events, [])

        // C. Setting disabled while focus is away retains detached recovery state.
        let fieldC = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242)
        let controllerC = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: fieldC.makeBridge())
        let idC = UUID().uuidString
        controllerC.beginSession(
            dictationID: idC,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldC, baselineValue: "", anchorLocation: 0, pid: 4242)
        )
        controllerC.applyPartial("Partial", dictationID: idC, pasteManager: pasteManager)
        fieldC.frontmostPID = 9999
        controllerC.handleStreamingSettingDisabled()
        XCTAssertEqual(controllerC.activeTierDescription, "detached")
        let disabledCommit = await controllerC.commitFinalText(
            dictationID: idC,
            deliveryText: "Partial final.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .abortedAfterPartialInFieldWrite = disabledCommit else {
            return XCTFail("Expected detached recovery after setting disabled mid-stream, got \(disabledCommit)")
        }

        // D. Cancelling before first async write flushes awaits flush and reverts to baseline.
        let fieldD = SimulatedAXField(value: "", cursorLocation: 0)
        fieldD.asyncFlushMode = true
        let controllerD = LiveFieldStreamingController(
            overlay: MockOverlayPresenter(),
            axBridge: fieldD.makeBridge(onSleep: { duration in
                try? await Task.sleep(for: duration)
                fieldD.flushAsyncWrite()
            }),
            firstWriteProbeDelay: .milliseconds(10),
            asyncWriteSettleDelay: .milliseconds(10)
        )
        let idD = UUID().uuidString
        controllerD.beginSession(
            dictationID: idD,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldD, baselineValue: "", anchorLocation: 0)
        )
        controllerD.applyPartial("First", dictationID: idD, pasteManager: pasteManager)
        XCTAssertEqual(fieldD.value, "")
        controllerD.cancelSession(dictationID: idD)
        await controllerD.waitForPendingCleanupForTesting()
        XCTAssertEqual(controllerD.activeTierDescription, "idle")
        XCTAssertEqual(fieldD.value, "")
    }

    func testSecondDelayedAsyncWriteCoalescesNextPartialWithoutDetaching() async {
        let gate = AsyncSleepGate()
        let field = SimulatedAXField(value: "", cursorLocation: 0)
        field.asyncFlushMode = true
        let controller = LiveFieldStreamingController(
            overlay: MockOverlayPresenter(),
            axBridge: field.makeBridge(onSleep: { _ in await gate.wait() }),
            firstWriteProbeDelay: .milliseconds(20),
            asyncWriteSettleDelay: .milliseconds(20)
        )
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let dictationID = UUID().uuidString
        controller.beginSession(
            dictationID: dictationID,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field, baselineValue: "", anchorLocation: 0, bundleID: "com.conductor.app")
        )

        // Settle first async write -> enters async readback mode with verifiedStreamedText = "First".
        controller.applyPartial("first", dictationID: dictationID, pasteManager: pasteManager)
        await gate.awaitSleepEntry(count: 1, controller: controller)
        field.flushAsyncWrite()
        gate.resumeAll()
        await waitUntilSettled(controller)
        XCTAssertEqual(field.value, "First")

        // Second async write is pending flush while third partial arrives immediately.
        controller.applyPartial("first second", dictationID: dictationID, pasteManager: pasteManager)
        await gate.awaitSleepEntry(count: 2, controller: controller)
        controller.applyPartial("first second third", dictationID: dictationID, pasteManager: pasteManager)
        XCTAssertEqual(controller.activeTierDescription, "in_field")

        // Flush second write -> settles and immediately dispatches coalesced third write.
        field.flushAsyncWrite()
        gate.resumeAll()
        await gate.awaitSleepEntry(count: 3, controller: controller)
        XCTAssertEqual(field.value, "First second")

        // Flush third write -> enters final commit cleanly.
        field.flushAsyncWrite()
        gate.resumeAll()
        await waitUntilSettled(controller)
        XCTAssertEqual(field.value, "First second third")

        let commitTask = Task {
            await controller.commitFinalText(
                dictationID: dictationID,
                deliveryText: "First, second, third.",
                targetApplication: nil,
                windowTitle: nil,
                browserURL: nil,
                isSelectionTransform: false,
                copyToClipboard: false,
                autoPaste: true,
                autoSend: false,
                captureReceipt: false,
                pasteManager: pasteManager
            )
        }
        await gate.awaitSleepEntry(count: 4, controller: controller)
        field.flushAsyncWrite()
        gate.resumeAll()

        let commit = await commitTask.value
        guard case .deliveredInField = commit else {
            return XCTFail("Expected in-field delivery after coalescing delayed async writes, got \(commit)")
        }
        XCTAssertEqual(field.value, "First, second, third.")
    }

    func testCommitChecksOwnershipAcrossSuspensionAndDoesNotClearNewerSession() async {
        let gate = AsyncSleepGate()
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        // A. Cancelling mid-commit before final swap prevents final AX mutation.
        let fieldA = SimulatedAXField(value: "", cursorLocation: 0)
        fieldA.asyncFlushMode = true
        let controllerA = LiveFieldStreamingController(
            overlay: MockOverlayPresenter(),
            axBridge: fieldA.makeBridge(onSleep: { _ in await gate.wait() })
        )
        let id1 = UUID().uuidString
        controllerA.beginSession(
            dictationID: id1,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldA, baselineValue: "", anchorLocation: 0)
        )
        controllerA.applyPartial("Hello", dictationID: id1, pasteManager: pasteManager)
        await gate.awaitSleepEntry(count: 1, controller: controllerA)
        fieldA.flushAsyncWrite()
        gate.resumeAll()
        await waitUntilSettled(controllerA)

        // Force pre-swap verification sleep by making readValue briefly unreadable on async field.
        fieldA.transientUnreadableValue = true
        let cancelCommitTask = Task {
            await controllerA.commitFinalText(
                dictationID: id1,
                deliveryText: "Hello final.",
                targetApplication: nil,
                windowTitle: nil,
                browserURL: nil,
                isSelectionTransform: false,
                copyToClipboard: false,
                autoPaste: true,
                autoSend: false,
                captureReceipt: false,
                pasteManager: pasteManager
            )
        }
        await gate.awaitSleepEntry(count: 2, controller: controllerA)
        fieldA.transientUnreadableValue = false
        controllerA.cancelSession(dictationID: id1)
        gate.resumeAll()

        let cancelResult = await cancelCommitTask.value
        guard case .cancelledDuringCommit = cancelResult else {
            return XCTFail("Expected cancelledDuringCommit when cancelled mid-sleep, got \(cancelResult)")
        }
        XCTAssertFalse(fieldA.setTextCalls.contains(" final."))

        // B. Starting dictation-2 while dictation-1 commit is suspended leaves dictation-2 intact.
        let gateB = AsyncSleepGate()
        let field1 = SimulatedAXField(value: "", cursorLocation: 0)
        field1.asyncFlushMode = true
        let field2 = SimulatedAXField(value: "", cursorLocation: 0, pid: 5252, windowID: 1002, fieldID: 2002)
        let controllerB = LiveFieldStreamingController(
            overlay: MockOverlayPresenter(),
            axBridge: field1.makeBridge(onSleep: { _ in await gateB.wait() })
        )
        let s1 = UUID().uuidString
        let s2 = UUID().uuidString
        controllerB.beginSession(
            dictationID: s1,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field1, baselineValue: "", anchorLocation: 0)
        )
        controllerB.applyPartial("Old", dictationID: s1, pasteManager: pasteManager)
        await gateB.awaitSleepEntry(count: 1, controller: controllerB)
        field1.flushAsyncWrite()
        gateB.resumeAll()
        await waitUntilSettled(controllerB)

        field1.transientUnreadableValue = true
        let oldCommitTask = Task {
            await controllerB.commitFinalText(
                dictationID: s1,
                deliveryText: "Old final.",
                targetApplication: nil,
                windowTitle: nil,
                browserURL: nil,
                isSelectionTransform: false,
                copyToClipboard: false,
                autoPaste: true,
                autoSend: false,
                captureReceipt: false,
                pasteManager: pasteManager
            )
        }
        await gateB.awaitSleepEntry(count: 2, controller: controllerB)

        controllerB.beginSession(
            dictationID: s2,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field2, baselineValue: "", anchorLocation: 0)
        )
        gateB.resumeAll()
        _ = await oldCommitTask.value

        XCTAssertTrue(controllerB.isActive(for: s2))
        XCTAssertEqual(controllerB.activeTierDescription, "in_field")
    }

    func testCommitReservesDeliveryLockBeforeFinalMutationAndRespectsClipboardOwnership() async {
        // A. Active PasteManager lock prevents final AX mutation and pasteboard overwrite.
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        pasteboard.clearContents()
        pasteboard.setString("Clipboard intact", forType: .string)

        let heldTarget = PasteManager.DeliveryTarget(
            application: nil, window: nil, field: nil, focus: .editable, windowTitle: nil, browserURL: nil
        )
        let heldTransaction = pasteManager.beginLiveInFieldDeliveryTransaction(
            deliveryTarget: heldTarget,
            clipboardText: nil
        )
        XCTAssertNotNil(heldTransaction)

        let field = SimulatedAXField(value: "", cursorLocation: 0)
        let controller = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: field.makeBridge())
        let id1 = UUID().uuidString
        controller.beginSession(
            dictationID: id1,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field, baselineValue: "", anchorLocation: 0)
        )
        controller.applyPartial("Partial words", dictationID: id1, pasteManager: pasteManager)

        let lockedCommit = await controller.commitFinalText(
            dictationID: id1,
            deliveryText: "Final words.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        heldTransaction?.end()

        guard case .abortedAfterPartialInFieldWrite(let lockedOutcome) = lockedCommit else {
            return XCTFail("Expected partial abort while delivery lock is held, got \(lockedCommit)")
        }
        XCTAssertFalse(lockedOutcome.delivered)
        XCTAssertFalse(lockedOutcome.copiedToClipboard)
        XCTAssertEqual(field.value, "Partial words")
        XCTAssertEqual(pasteboard.string(forType: .string), "Clipboard intact")

        // B. User copy during commit suspension must not be overwritten by partial recovery.
        let gate = AsyncSleepGate()
        let fieldB = SimulatedAXField(value: "", cursorLocation: 0)
        fieldB.asyncFlushMode = true
        let controllerB = LiveFieldStreamingController(
            overlay: MockOverlayPresenter(),
            axBridge: fieldB.makeBridge(onSleep: { _ in await gate.wait() })
        )
        let id2 = UUID().uuidString
        controllerB.beginSession(
            dictationID: id2,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldB, baselineValue: "", anchorLocation: 0)
        )
        controllerB.applyPartial("Start", dictationID: id2, pasteManager: pasteManager)
        await gate.awaitSleepEntry(count: 1, controller: controllerB)
        fieldB.flushAsyncWrite()
        gate.resumeAll()
        await waitUntilSettled(controllerB)

        fieldB.transientUnreadableValue = true
        let recoveryCommitTask = Task {
            await controllerB.commitFinalText(
                dictationID: id2,
                deliveryText: "Start finish.",
                targetApplication: nil,
                windowTitle: nil,
                browserURL: nil,
                isSelectionTransform: false,
                copyToClipboard: false,
                autoPaste: true,
                autoSend: false,
                captureReceipt: false,
                pasteManager: pasteManager
            )
        }
        await gate.awaitSleepEntry(count: 2, controller: controllerB)
        pasteboard.clearContents()
        pasteboard.setString("User copy", forType: .string)
        gate.resumeAll()

        let recoveryCommit = await recoveryCommitTask.value
        guard case .abortedAfterPartialInFieldWrite(let recoveryOutcome) = recoveryCommit else {
            return XCTFail("Expected partial recovery when field remains unreadable, got \(recoveryCommit)")
        }
        XCTAssertFalse(recoveryOutcome.copiedToClipboard)
        XCTAssertEqual(pasteboard.string(forType: .string), "User copy")
    }

    func testDelayedFirstWriteWithAdvancedCaretNeverFallsThroughToDoublePaste() async {
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        // A. Stop-during-probe when caret advanced immediately and value hasn't flushed yet.
        let fieldA = SimulatedAXField(value: "", cursorLocation: 0)
        fieldA.asyncFlushMode = true
        let controllerA = LiveFieldStreamingController(
            overlay: MockOverlayPresenter(),
            axBridge: fieldA.makeBridge(),
            firstWriteProbeDelay: .milliseconds(5)
        )
        let idA = UUID().uuidString
        controllerA.beginSession(
            dictationID: idA,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldA, baselineValue: "", anchorLocation: 0)
        )
        controllerA.applyPartial("Hello", dictationID: idA, pasteManager: pasteManager)
        XCTAssertEqual(fieldA.value, "")
        XCTAssertEqual(fieldA.selectedRange.location, 5)

        let stopCommit = await controllerA.commitFinalText(
            dictationID: idA,
            deliveryText: "Hello.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .abortedAfterPartialInFieldWrite(let stopOutcome) = stopCommit else {
            return XCTFail("Delayed first write with advanced caret must never fall through, got \(stopCommit)")
        }
        XCTAssertTrue(stopOutcome.partiallyDelivered)
        XCTAssertTrue(stopOutcome.copiedToClipboard)

        // B. Background probe expires with advanced caret and un-flushed value -> detached, not overlay.
        let gate = AsyncSleepGate()
        let fieldB = SimulatedAXField(value: "", cursorLocation: 0)
        fieldB.asyncFlushMode = true
        let overlayB = MockOverlayPresenter()
        let controllerB = LiveFieldStreamingController(
            overlay: overlayB,
            axBridge: fieldB.makeBridge(onSleep: { _ in await gate.wait() })
        )
        let idB = UUID().uuidString
        controllerB.beginSession(
            dictationID: idB,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldB, baselineValue: "", anchorLocation: 0)
        )
        controllerB.applyPartial("Hello", dictationID: idB, pasteManager: pasteManager)
        await gate.awaitSleepEntry(count: 1, controller: controllerB)
        gate.resumeAll()
        await waitUntilSettled(controllerB)

        XCTAssertEqual(controllerB.activeTierDescription, "detached")
        XCTAssertEqual(overlayB.events, [])

        let bgCommit = await controllerB.commitFinalText(
            dictationID: idB,
            deliveryText: "Hello.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .abortedAfterPartialInFieldWrite = bgCommit else {
            return XCTFail("Detached probe expiry must abort for partial recovery, got \(bgCommit)")
        }
    }

    func testUserCopyDuringEarlyProbeSettleSleepIsPreservedOnPartialRecovery() async {
        let gate = AsyncSleepGate()
        let field = SimulatedAXField(value: "", cursorLocation: 0)
        field.asyncFlushMode = true
        let controller = LiveFieldStreamingController(
            overlay: MockOverlayPresenter(),
            axBridge: field.makeBridge(onSleep: { _ in await gate.wait() })
        )
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let id = UUID().uuidString
        controller.beginSession(
            dictationID: id,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field, baselineValue: "", anchorLocation: 0)
        )
        controller.applyPartial("First", dictationID: id, pasteManager: pasteManager)
        await gate.awaitSleepEntry(count: 1, controller: controller)

        let commitTask = Task {
            await controller.commitFinalText(
                dictationID: id,
                deliveryText: "First.",
                targetApplication: nil,
                windowTitle: nil,
                browserURL: nil,
                isSelectionTransform: false,
                copyToClipboard: false,
                autoPaste: true,
                autoSend: false,
                captureReceipt: false,
                pasteManager: pasteManager
            )
        }
        await gate.awaitSleepEntry(count: 2, controller: controller)

        // User copies while commit is settling the pending first write (before transaction reservation).
        pasteboard.clearContents()
        pasteboard.setString("New user copy", forType: .string)
        gate.resumeAll()

        let result = await commitTask.value
        guard case .abortedAfterPartialInFieldWrite(let outcome) = result else {
            return XCTFail("Expected partial recovery when first write stays un-flushed, got \(result)")
        }
        XCTAssertFalse(outcome.copiedToClipboard)
        XCTAssertEqual(pasteboard.string(forType: .string), "New user copy")
    }

    func testCancelWhileFinalReplacementIsFlushingRevertsCancelledFinalTranscript() async {
        let gate = AsyncSleepGate()
        let field = SimulatedAXField(value: "", cursorLocation: 0)
        field.asyncFlushMode = true
        let controller = LiveFieldStreamingController(
            overlay: MockOverlayPresenter(),
            axBridge: field.makeBridge(onSleep: { _ in await gate.wait() })
        )
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let id = UUID().uuidString
        controller.beginSession(
            dictationID: id,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field, baselineValue: "", anchorLocation: 0)
        )
        controller.applyPartial("Hello", dictationID: id, pasteManager: pasteManager)
        await gate.awaitSleepEntry(count: 1, controller: controller)
        field.flushAsyncWrite()
        gate.resumeAll()
        await waitUntilSettled(controller)
        XCTAssertEqual(field.value, "Hello")

        let commitTask = Task {
            await controller.commitFinalText(
                dictationID: id,
                deliveryText: "Hello final.",
                targetApplication: nil,
                windowTitle: nil,
                browserURL: nil,
                isSelectionTransform: false,
                copyToClipboard: false,
                autoPaste: true,
                autoSend: false,
                captureReceipt: false,
                pasteManager: pasteManager
            )
        }
        // Final AX replacement queued in pendingVisibleValue and caret advanced to 12; commit waits for flush.
        await gate.awaitSleepEntry(count: 2, controller: controller)

        controller.cancelSession(dictationID: id)
        await gate.awaitSleepEntry(count: 3, controller: controller)

        // Flush "Hello final." and let cleanup task observe it and enqueue empty-string rollback.
        field.flushAsyncWrite()
        gate.resumeAll()
        await gate.awaitSleepEntry(count: 4, controller: controller)

        // Flush the deletion rollback back to baseline "".
        field.flushAsyncWrite()
        gate.resumeAll()

        let commit = await commitTask.value
        await controller.waitForPendingCleanupForTesting()

        guard case .cancelledDuringCommit = commit else {
            return XCTFail("Expected cancelledDuringCommit, got \(commit)")
        }
        XCTAssertEqual(field.value, "")
        XCTAssertEqual(controller.activeTierDescription, "idle")
    }

    func testSupersededCommitDuringAutoSendDelaySuppressesReturnAndRecoveryCopy() async {
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        pasteboard.clearContents()
        pasteboard.setString("Existing clipboard", forType: .string)

        var postReturnCount = 0

        // A. Cancelled during auto-send delay while the same field stays focused.
        let fieldA = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2001)
        let controllerA = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: fieldA.makeBridge())
        let idA = UUID().uuidString
        pasteManager.syntheticInputHooks = .init(
            targetIsCurrent: { _ in true },
            isSecureInputActive: { false },
            blockingModifierFlags: { [] },
            sleep: { _ in
                controllerA.cancelSession(dictationID: idA)
            },
            postPasteShortcut: { true },
            postReturnKey: {
                postReturnCount += 1
                return true
            }
        )
        controllerA.beginSession(
            dictationID: idA,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldA, baselineValue: "", anchorLocation: 0)
        )
        controllerA.applyPartial("Send this", dictationID: idA, pasteManager: pasteManager)
        let cancelOutcome = await controllerA.commitFinalText(
            dictationID: idA,
            deliveryText: "Send this.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: true,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .deliveredInField(let aOutcome) = cancelOutcome else {
            return XCTFail("Expected deliveredInField outcome, got \(cancelOutcome)")
        }
        XCTAssertFalse(aOutcome.sent)
        XCTAssertFalse(aOutcome.copiedToClipboard)
        XCTAssertEqual(postReturnCount, 0)
        XCTAssertEqual(pasteboard.string(forType: .string), "Existing clipboard")

        // B. Superseded by beginSession during auto-send delay on same focused field.
        let fieldB = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2001)
        let fieldB2 = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2002)
        let controllerB = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: fieldB.makeBridge())
        let idB1 = UUID().uuidString
        let idB2 = UUID().uuidString
        let fieldB2Context = makeContext(for: fieldB2, baselineValue: "", anchorLocation: 0)
        pasteManager.syntheticInputHooks = .init(
            targetIsCurrent: { _ in true },
            isSecureInputActive: { false },
            blockingModifierFlags: { [] },
            sleep: { _ in
                controllerB.beginSession(
                    dictationID: idB2,
                    targetApplication: nil,
                    windowTitle: nil,
                    browserURL: nil,
                    deliveryMode: .automatic,
                    pasteManager: pasteManager,
                    pinnedDisplayId: { nil },
                    axContextOverride: fieldB2Context
                )
            },
            postPasteShortcut: { true },
            postReturnKey: {
                postReturnCount += 1
                return true
            }
        )
        controllerB.beginSession(
            dictationID: idB1,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldB, baselineValue: "", anchorLocation: 0)
        )
        controllerB.applyPartial("First draft", dictationID: idB1, pasteManager: pasteManager)
        let supersededOutcome = await controllerB.commitFinalText(
            dictationID: idB1,
            deliveryText: "First draft.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: true,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .deliveredInField(let bOutcome) = supersededOutcome else {
            return XCTFail("Expected deliveredInField outcome, got \(supersededOutcome)")
        }
        XCTAssertFalse(bOutcome.sent)
        XCTAssertFalse(bOutcome.copiedToClipboard)
        XCTAssertEqual(postReturnCount, 0)
        XCTAssertTrue(controllerB.isActive(for: idB2))
        XCTAssertEqual(pasteboard.string(forType: .string), "Existing clipboard")

        // C. Cancelled during waitForSyntheticInputModifiersToSettle inside sendReturn.
        let fieldC = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2001)
        let controllerC = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: fieldC.makeBridge())
        let idC = UUID().uuidString
        var sleepPhase = 0
        var modifierChecks = 0
        pasteManager.syntheticInputHooks = .init(
            targetIsCurrent: { _ in true },
            isSecureInputActive: { false },
            blockingModifierFlags: {
                modifierChecks += 1
                return modifierChecks == 1 ? .maskShift : []
            },
            sleep: { _ in
                sleepPhase += 1
                if sleepPhase == 2 {
                    controllerC.cancelSession(dictationID: idC)
                }
            },
            postPasteShortcut: { true },
            postReturnKey: {
                postReturnCount += 1
                return true
            }
        )
        controllerC.beginSession(
            dictationID: idC,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldC, baselineValue: "", anchorLocation: 0)
        )
        controllerC.applyPartial("Mod test", dictationID: idC, pasteManager: pasteManager)
        let modOutcome = await controllerC.commitFinalText(
            dictationID: idC,
            deliveryText: "Mod test.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: true,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .deliveredInField(let cOutcome) = modOutcome else {
            return XCTFail("Expected deliveredInField outcome, got \(modOutcome)")
        }
        XCTAssertFalse(cOutcome.sent)
        XCTAssertFalse(cOutcome.copiedToClipboard)
        XCTAssertEqual(postReturnCount, 0)
        XCTAssertNil(pasteManager.lastDeliveryFailure)
        XCTAssertEqual(pasteboard.string(forType: .string), "Existing clipboard")
    }

    func testSynchronousFirstWriteFollowedByDelayedSecondWriteSettlesWithoutDetaching() async {
        let gate = AsyncSleepGate()
        let field = SimulatedAXField(value: "", cursorLocation: 0)
        let controller = LiveFieldStreamingController(
            overlay: MockOverlayPresenter(),
            axBridge: field.makeBridge(onSleep: { _ in await gate.wait() })
        )
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let id = UUID().uuidString
        controller.beginSession(
            dictationID: id,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field, baselineValue: "", anchorLocation: 0)
        )

        // First write lands synchronously (usesAsyncAXReadback remains false).
        controller.applyPartial("first", dictationID: id, pasteManager: pasteManager)
        XCTAssertEqual(field.value, "First")
        XCTAssertEqual(controller.activeTierDescription, "in_field")

        // Second write now flushes asynchronously: controller must enter settle path instead of detaching.
        field.asyncFlushMode = true
        controller.applyPartial("first second", dictationID: id, pasteManager: pasteManager)
        await gate.awaitSleepEntry(count: 1, controller: controller)
        field.flushAsyncWrite()
        gate.resumeAll()
        await waitUntilSettled(controller)

        XCTAssertEqual(controller.activeTierDescription, "in_field")
        XCTAssertEqual(field.value, "First second")

        let commitTask = Task {
            await controller.commitFinalText(
                dictationID: id,
                deliveryText: "First, second.",
                targetApplication: nil,
                windowTitle: nil,
                browserURL: nil,
                isSelectionTransform: false,
                copyToClipboard: false,
                autoPaste: true,
                autoSend: false,
                captureReceipt: false,
                pasteManager: pasteManager
            )
        }
        await gate.awaitSleepEntry(count: 2, controller: controller)
        field.flushAsyncWrite()
        gate.resumeAll()

        let commit = await commitTask.value
        guard case .deliveredInField = commit else {
            return XCTFail("Expected in-field delivery after delayed second write, got \(commit)")
        }
        XCTAssertEqual(field.value, "First, second.")
    }

    func testMiddleRevisionFlushPreservesUserSelectionAndDetaches() async {
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        // A. Background settle after middle-of-span revision when user created a selection mid-flush.
        let gateA = AsyncSleepGate()
        let fieldA = SimulatedAXField(value: "", cursorLocation: 0)
        fieldA.asyncFlushMode = true
        let controllerA = LiveFieldStreamingController(
            overlay: MockOverlayPresenter(),
            axBridge: fieldA.makeBridge(onSleep: { _ in await gateA.wait() })
        )
        let idA = UUID().uuidString
        controllerA.beginSession(
            dictationID: idA,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldA, baselineValue: "", anchorLocation: 0)
        )
        controllerA.applyPartial("Hello world", dictationID: idA, pasteManager: pasteManager)
        await gateA.awaitSleepEntry(count: 1, controller: controllerA)
        fieldA.flushAsyncWrite()
        gateA.resumeAll()
        await waitUntilSettled(controllerA)

        controllerA.applyPartial("Hi world", dictationID: idA, pasteManager: pasteManager)
        await gateA.awaitSleepEntry(count: 2, controller: controllerA)
        fieldA.selectedRange = CFRange(location: 0, length: 4)
        controllerA.applyPartial("Hi world again", dictationID: idA, pasteManager: pasteManager)
        fieldA.flushAsyncWrite()
        gateA.resumeAll()
        await waitUntilSettled(controllerA)

        XCTAssertEqual(controllerA.activeTierDescription, "detached")
        XCTAssertEqual(fieldA.selectedRange.location, 0)
        XCTAssertEqual(fieldA.selectedRange.length, 4)
        XCTAssertEqual(fieldA.value, "Hi world")

        // B. Commit-time settle after middle-of-span revision when user created a selection mid-flush.
        let gateB = AsyncSleepGate()
        let fieldB = SimulatedAXField(value: "", cursorLocation: 0)
        fieldB.asyncFlushMode = true
        let controllerB = LiveFieldStreamingController(
            overlay: MockOverlayPresenter(),
            axBridge: fieldB.makeBridge(onSleep: { _ in await gateB.wait() })
        )
        let idB = UUID().uuidString
        controllerB.beginSession(
            dictationID: idB,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldB, baselineValue: "", anchorLocation: 0)
        )
        controllerB.applyPartial("Hello world", dictationID: idB, pasteManager: pasteManager)
        await gateB.awaitSleepEntry(count: 1, controller: controllerB)
        fieldB.flushAsyncWrite()
        gateB.resumeAll()
        await waitUntilSettled(controllerB)

        controllerB.applyPartial("Hi world", dictationID: idB, pasteManager: pasteManager)
        await gateB.awaitSleepEntry(count: 2, controller: controllerB)
        let commitTask = Task {
            await controllerB.commitFinalText(
                dictationID: idB,
                deliveryText: "Hi world.",
                targetApplication: nil,
                windowTitle: nil,
                browserURL: nil,
                isSelectionTransform: false,
                copyToClipboard: false,
                autoPaste: true,
                autoSend: false,
                captureReceipt: false,
                pasteManager: pasteManager
            )
        }
        await gateB.awaitSleepEntry(count: 3, controller: controllerB)
        fieldB.selectedRange = CFRange(location: 0, length: 4)
        fieldB.flushAsyncWrite()
        gateB.resumeAll()

        let commit = await commitTask.value
        guard case .abortedAfterPartialInFieldWrite = commit else {
            return XCTFail("Expected partial recovery when user moved selection during flush, got \(commit)")
        }
        XCTAssertEqual(fieldB.selectedRange.location, 0)
        XCTAssertEqual(fieldB.selectedRange.length, 4)

        // C. User selection created during post-swap final readback blocks auto-send and preserves selection.
        let gateC = AsyncSleepGate()
        let fieldC = SimulatedAXField(value: "", cursorLocation: 0)
        fieldC.asyncFlushMode = true
        let controllerC = LiveFieldStreamingController(
            overlay: MockOverlayPresenter(),
            axBridge: fieldC.makeBridge(onSleep: { _ in await gateC.wait() })
        )
        var postReturnCount = 0
        pasteManager.syntheticInputHooks = .init(
            targetIsCurrent: { _ in true },
            isSecureInputActive: { false },
            blockingModifierFlags: { [] },
            sleep: { _ in },
            postPasteShortcut: { true },
            postReturnKey: {
                postReturnCount += 1
                return true
            }
        )
        let idC = UUID().uuidString
        controllerC.beginSession(
            dictationID: idC,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldC, baselineValue: "", anchorLocation: 0)
        )
        controllerC.applyPartial("Hello world!", dictationID: idC, pasteManager: pasteManager)
        await gateC.awaitSleepEntry(count: 1, controller: controllerC)
        fieldC.flushAsyncWrite()
        gateC.resumeAll()
        await waitUntilSettled(controllerC)

        let finalCommitTask = Task {
            await controllerC.commitFinalText(
                dictationID: idC,
                deliveryText: "Hi world!",
                targetApplication: nil,
                windowTitle: nil,
                browserURL: nil,
                isSelectionTransform: false,
                copyToClipboard: false,
                autoPaste: true,
                autoSend: true,
                captureReceipt: false,
                pasteManager: pasteManager
            )
        }
        await gateC.awaitSleepEntry(count: 2, controller: controllerC)
        fieldC.selectedRange = CFRange(location: 0, length: 3)
        fieldC.flushAsyncWrite()
        gateC.resumeAll()

        let finalCommit = await finalCommitTask.value
        guard case .abortedAfterPartialInFieldWrite(let finalOutcome) = finalCommit else {
            return XCTFail("Expected partial recovery when user selected text during final readback, got \(finalCommit)")
        }
        XCTAssertFalse(finalOutcome.sent)
        XCTAssertEqual(postReturnCount, 0)
        XCTAssertEqual(fieldC.selectedRange.location, 0)
        XCTAssertEqual(fieldC.selectedRange.length, 3)
    }

    func testCancelDoesNotDeleteUserSuffixWhenStaleValueDisagreesWithPendingCaret() async {
        let gate = AsyncSleepGate()
        let field = SimulatedAXField(value: " paragraph", cursorLocation: 0)
        field.asyncFlushMode = true
        let controller = LiveFieldStreamingController(
            overlay: MockOverlayPresenter(),
            axBridge: field.makeBridge(onSleep: { _ in await gate.wait() })
        )
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let id = UUID().uuidString
        controller.beginSession(
            dictationID: id,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field, baselineValue: " paragraph", anchorLocation: 0)
        )
        controller.applyPartial("Hello world", dictationID: id, pasteManager: pasteManager)
        await gate.awaitSleepEntry(count: 1, controller: controller)
        field.flushAsyncWrite()
        gate.resumeAll()
        await waitUntilSettled(controller)
        XCTAssertEqual(field.value, "Hello world paragraph")
        XCTAssertEqual(field.selectedRange.location, 11)

        let commitTask = Task {
            await controller.commitFinalText(
                dictationID: id,
                deliveryText: "Hi",
                targetApplication: nil,
                windowTitle: nil,
                browserURL: nil,
                isSelectionTransform: false,
                copyToClipboard: false,
                autoPaste: true,
                autoSend: false,
                captureReceipt: false,
                pasteManager: pasteManager
            )
        }
        await gate.awaitSleepEntry(count: 2, controller: controller)
        XCTAssertEqual(field.selectedRange.location, 2)

        controller.cancelSession(dictationID: id)
        await gate.awaitSleepEntry(count: 3, controller: controller)

        // Resume cleanup WITHOUT flushing "Hi paragraph" so cleanup sees stale "Hello world" with caret 2.
        gate.resumeAll()
        let commit = await commitTask.value
        await controller.waitForPendingCleanupForTesting()
        field.flushAsyncWrite()

        guard case .cancelledDuringCommit = commit else {
            return XCTFail("Expected cancelledDuringCommit, got \(commit)")
        }
        XCTAssertFalse(field.setTextCalls.contains(""))
        XCTAssertEqual(field.value, "Hi paragraph")
    }

    func testAutoSendBlockedWhenUserEditsOrSelectsDuringSendDelay() async {
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        var postReturnCount = 0

        // A. User edits the field during sendDelay while the same field keeps focus.
        let fieldA = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2001)
        let controllerA = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: fieldA.makeBridge())
        pasteManager.syntheticInputHooks = .init(
            targetIsCurrent: { _ in true },
            isSecureInputActive: { false },
            blockingModifierFlags: { [] },
            sleep: { _ in
                fieldA.value = "Massage!"
            },
            postPasteShortcut: { true },
            postReturnKey: {
                postReturnCount += 1
                return true
            }
        )
        let idA = UUID().uuidString
        let contextA = makeContext(for: fieldA, baselineValue: "", anchorLocation: 0)
        controllerA.beginSession(
            dictationID: idA,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: contextA
        )
        controllerA.applyPartial("Message", dictationID: idA, pasteManager: pasteManager)
        let commitA = await controllerA.commitFinalText(
            dictationID: idA,
            deliveryText: "Message!",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: true,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .deliveredInField(let outcomeA) = commitA else {
            return XCTFail("Expected deliveredInField outcome, got \(commitA)")
        }
        XCTAssertFalse(outcomeA.sent)
        XCTAssertEqual(postReturnCount, 0)
        XCTAssertEqual(pasteManager.lastDeliveryFailure, .destinationChanged)

        // B. User creates a selection during sendDelay while field value is unchanged and focused.
        let fieldB = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2001)
        let controllerB = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: fieldB.makeBridge())
        pasteManager.syntheticInputHooks = .init(
            targetIsCurrent: { _ in true },
            isSecureInputActive: { false },
            blockingModifierFlags: { [] },
            sleep: { _ in
                fieldB.selectedRange = CFRange(location: 0, length: 4)
            },
            postPasteShortcut: { true },
            postReturnKey: {
                postReturnCount += 1
                return true
            }
        )
        let idB = UUID().uuidString
        let contextB = makeContext(for: fieldB, baselineValue: "", anchorLocation: 0)
        controllerB.beginSession(
            dictationID: idB,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: contextB
        )
        controllerB.applyPartial("Hello there", dictationID: idB, pasteManager: pasteManager)
        let commitB = await controllerB.commitFinalText(
            dictationID: idB,
            deliveryText: "Hello there!",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: true,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .deliveredInField(let outcomeB) = commitB else {
            return XCTFail("Expected deliveredInField outcome, got \(commitB)")
        }
        XCTAssertFalse(outcomeB.sent)
        XCTAssertEqual(postReturnCount, 0)
        XCTAssertEqual(fieldB.selectedRange.location, 0)
        XCTAssertEqual(fieldB.selectedRange.length, 4)
    }

    func testAsyncRollbackPreservesUserSelectionAndBlocksFallthroughInsert() async {
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        // A. Async Markdown rollback where user selects text during deletion settle.
        let gateA = AsyncSleepGate()
        let fieldA = SimulatedAXField(value: "Intro ", cursorLocation: 6)
        fieldA.asyncFlushMode = true
        let controllerA = LiveFieldStreamingController(
            overlay: MockOverlayPresenter(),
            axBridge: fieldA.makeBridge(onSleep: { _ in await gateA.wait() })
        )
        let idA = UUID().uuidString
        let contextA = makeContext(for: fieldA, baselineValue: "Intro ", anchorLocation: 6)
        controllerA.beginSession(
            dictationID: idA,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: contextA
        )
        controllerA.applyPartial("Open docs", dictationID: idA, pasteManager: pasteManager)
        await gateA.awaitSleepEntry(count: 1, controller: controllerA)
        fieldA.flushAsyncWrite()
        gateA.resumeAll()
        await waitUntilSettled(controllerA)

        let rollbackTask = Task {
            await controllerA.commitFinalText(
                dictationID: idA,
                deliveryText: "[Open docs](https://example.com)",
                targetApplication: nil,
                windowTitle: nil,
                browserURL: nil,
                isSelectionTransform: false,
                copyToClipboard: false,
                autoPaste: true,
                autoSend: false,
                captureReceipt: false,
                pasteManager: pasteManager
            )
        }
        await gateA.awaitSleepEntry(count: 2, controller: controllerA)
        fieldA.selectedRange = CFRange(location: 0, length: 5)
        fieldA.flushAsyncWrite()
        gateA.resumeAll()

        let rollbackCommit = await rollbackTask.value
        guard case .abortedAfterPartialInFieldWrite = rollbackCommit else {
            return XCTFail("Selection made during rollback settle must block fallthrough paste, got \(rollbackCommit)")
        }
        XCTAssertEqual(fieldA.value, "Intro ")
        XCTAssertEqual(fieldA.selectedRange.location, 0)
        XCTAssertEqual(fieldA.selectedRange.length, 5)

        // B. Async cancel cleanup preserves user selection made while deletion settles.
        let gateB = AsyncSleepGate()
        let fieldB = SimulatedAXField(value: "Intro ", cursorLocation: 6)
        fieldB.asyncFlushMode = true
        let controllerB = LiveFieldStreamingController(
            overlay: MockOverlayPresenter(),
            axBridge: fieldB.makeBridge(onSleep: { _ in await gateB.wait() })
        )
        let idB = UUID().uuidString
        let contextB = makeContext(for: fieldB, baselineValue: "Intro ", anchorLocation: 6)
        controllerB.beginSession(
            dictationID: idB,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: contextB
        )
        controllerB.applyPartial("Open docs", dictationID: idB, pasteManager: pasteManager)
        await gateB.awaitSleepEntry(count: 1, controller: controllerB)
        fieldB.flushAsyncWrite()
        gateB.resumeAll()
        await waitUntilSettled(controllerB)

        controllerB.cancelSession(dictationID: idB)
        await gateB.awaitSleepEntry(count: 2, controller: controllerB)
        fieldB.selectedRange = CFRange(location: 0, length: 5)
        fieldB.flushAsyncWrite()
        gateB.resumeAll()
        await controllerB.waitForPendingCleanupForTesting()

        XCTAssertEqual(fieldB.value, "Intro ")
        XCTAssertEqual(fieldB.selectedRange.location, 0)
        XCTAssertEqual(fieldB.selectedRange.length, 5)
    }

    func testFinalReadbackFocusLossSkipsCaretParkingAndReturnsPartialRecovery() async {
        let gate = AsyncSleepGate()
        let field = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2001)
        let otherField = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2002)
        field.asyncFlushMode = true
        let controller = LiveFieldStreamingController(
            overlay: MockOverlayPresenter(),
            axBridge: field.makeBridge(onSleep: { _ in await gate.wait() })
        )
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let id = UUID().uuidString
        let context = makeContext(for: field, baselineValue: "", anchorLocation: 0)
        controller.beginSession(
            dictationID: id,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: context
        )
        controller.applyPartial("Hello world!", dictationID: id, pasteManager: pasteManager)
        await gate.awaitSleepEntry(count: 1, controller: controller)
        field.flushAsyncWrite()
        gate.resumeAll()
        await waitUntilSettled(controller)

        let commitTask = Task {
            await controller.commitFinalText(
                dictationID: id,
                deliveryText: "Hi world!",
                targetApplication: nil,
                windowTitle: nil,
                browserURL: nil,
                isSelectionTransform: false,
                copyToClipboard: false,
                autoPaste: true,
                autoSend: false,
                captureReceipt: false,
                pasteManager: pasteManager
            )
        }
        await gate.awaitSleepEntry(count: 2, controller: controller)
        let rangeCallsBeforeFocusLoss = field.setRangeCalls.count
        field.focusedFieldElement = otherField.fieldElement
        field.flushAsyncWrite()
        gate.resumeAll()

        let commit = await commitTask.value
        guard case .abortedAfterPartialInFieldWrite = commit else {
            return XCTFail("Expected partial recovery when focus moved away during final readback, got \(commit)")
        }
        XCTAssertEqual(field.setRangeCalls.count, rangeCallsBeforeFocusLoss)
    }

    // MARK: - Tier 2 Overlay Lifecycle Tests

    func testTier2OverlayLifecycleStreamsRefinesAndHidesOnCommit() async {
        let overlay = MockOverlayPresenter()
        let controller = LiveFieldStreamingController(overlay: overlay)
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let dictationID = UUID().uuidString
        controller.beginSession(
            dictationID: dictationID,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .clipboard,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            allowsInFieldAX: false
        )
        XCTAssertEqual(controller.activeTierDescription, "cursor_overlay")

        controller.applyPartial("   ", dictationID: dictationID, pasteManager: pasteManager)
        XCTAssertEqual(overlay.events, [.begin])

        controller.applyPartial("Slack message", dictationID: dictationID, pasteManager: pasteManager)
        controller.markRefining(dictationID: dictationID)
        let commit = await controller.commitFinalText(
            dictationID: dictationID,
            deliveryText: "Slack message.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )

        guard case .fallthroughToStandardDelivery = commit else {
            return XCTFail("Expected cursor overlay session to fall through to PasteManager")
        }
        XCTAssertEqual(overlay.events, [
            .begin,
            .update("Slack message"),
            .markRefining,
            .hide(animated: true),
        ])
        XCTAssertEqual(controller.activeTierDescription, "idle")
    }

    func testStopTargetTimeoutNilHandlesCommitsWhenMarkRefiningVerifiedFocusAndAbortsWhenFocusMoved() async {
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let timedOutStopTarget = PasteManager.DeliveryTarget(
            application: nil,
            window: nil,
            field: nil,
            focus: .unknown,
            windowTitle: nil,
            browserURL: nil
        )

        // A. Stop target timed out reading AX handles, while markRefining verified focus remained on fieldA.
        let fieldA = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2001)
        let controllerA = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: fieldA.makeBridge())
        let idA = UUID().uuidString
        controllerA.beginSession(
            dictationID: idA,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldA, baselineValue: "", anchorLocation: 0)
        )
        controllerA.applyPartial("Hello", dictationID: idA, pasteManager: pasteManager)
        controllerA.markRefining(dictationID: idA)
        let commitA = await controllerA.commitFinalText(
            dictationID: idA,
            deliveryText: "Hello world.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            stopDeliveryTarget: timedOutStopTarget,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .deliveredInField(let outcomeA) = commitA else {
            return XCTFail("Expected in-field commit when markRefining verified focus despite timed-out stop target, got \(commitA)")
        }
        XCTAssertTrue(outcomeA.delivered)
        XCTAssertEqual(fieldA.value, "Hello world.")

        // B. Focus moved away at stop time (recorded by markRefining), then returned before commit: must abort.
        let fieldB = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2001)
        let otherField = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2002)
        let controllerB = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: fieldB.makeBridge())
        let idB = UUID().uuidString
        controllerB.beginSession(
            dictationID: idB,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldB, baselineValue: "", anchorLocation: 0)
        )
        controllerB.applyPartial("Draft", dictationID: idB, pasteManager: pasteManager)
        fieldB.focusedFieldElement = otherField.fieldElement
        controllerB.markRefining(dictationID: idB)
        fieldB.focusedFieldElement = fieldB.fieldElement
        let commitB = await controllerB.commitFinalText(
            dictationID: idB,
            deliveryText: "Draft final.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            stopDeliveryTarget: timedOutStopTarget,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .abortedAfterPartialInFieldWrite = commitB else {
            return XCTFail("Expected abort when focus moved away at stop time, got \(commitB)")
        }
        XCTAssertEqual(fieldB.value, "Draft")

        // C. Without markRefining confirmation, nil AX handles on stopDeliveryTarget remain rejected.
        let fieldC = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2001)
        let controllerC = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: fieldC.makeBridge())
        let idC = UUID().uuidString
        controllerC.beginSession(
            dictationID: idC,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: fieldC, baselineValue: "", anchorLocation: 0)
        )
        controllerC.applyPartial("Strict", dictationID: idC, pasteManager: pasteManager)
        let commitC = await controllerC.commitFinalText(
            dictationID: idC,
            deliveryText: "Strict final.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            stopDeliveryTarget: timedOutStopTarget,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .abortedAfterPartialInFieldWrite = commitC else {
            return XCTFail("Expected abort without stop-time focus confirmation, got \(commitC)")
        }
        XCTAssertEqual(fieldC.value, "Strict")
    }

    func testLiveStreamingAXTimeoutHasHeadroomForLargeFields() {
        XCTAssertGreaterThanOrEqual(PasteManager.liveStreamingAXTimeoutSeconds, 0.20)
        XCTAssertGreaterThanOrEqual(LiveFieldAXBridge.liveStreamingAXTimeoutSeconds, 0.20)
    }

    func testStopFocusMismatchWithMarkdownLinkAbortsInsteadOfFallingThroughToStandardPaste() async {
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let field = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2001)
        let otherField = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2002)
        let controller = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: field.makeBridge())
        let dictationID = UUID().uuidString

        controller.beginSession(
            dictationID: dictationID,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(for: field, baselineValue: "", anchorLocation: 0)
        )
        controller.applyPartial("Check link", dictationID: dictationID, pasteManager: pasteManager)

        // Focus was elsewhere when speech stopped (markRefining recorded stopFocusMatched = false),
        // then returned before commit. A Markdown-link final text must abort rather than reverting
        // and handing off to standard paste on timed-out stop handles.
        field.focusedFieldElement = otherField.fieldElement
        controller.markRefining(dictationID: dictationID)
        field.focusedFieldElement = field.fieldElement

        let timedOutStopTarget = PasteManager.DeliveryTarget(
            application: nil,
            window: nil,
            field: nil,
            focus: .unknown,
            windowTitle: nil,
            browserURL: nil
        )
        let commit = await controller.commitFinalText(
            dictationID: dictationID,
            deliveryText: "Check [docs](https://example.com)",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            stopDeliveryTarget: timedOutStopTarget,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .abortedAfterPartialInFieldWrite = commit else {
            return XCTFail("Expected abort when stop focus mismatched on Markdown link delivery, got \(commit)")
        }
        XCTAssertEqual(field.value, "Check link")
    }

    func testTimedOutBrowserStopTargetVerifiesLiveDocumentURL() async {
        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let timedOutStopTarget = PasteManager.DeliveryTarget(
            application: nil,
            window: nil,
            field: nil,
            focus: .unknown,
            windowTitle: nil,
            browserURL: nil
        )

        // A. In-place navigation before markRefining with the same reused AX elements must abort.
        let fieldA = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2001)
        fieldA.documentURL = "https://docs.example.com/1"
        let controllerA = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: fieldA.makeBridge())
        let idA = UUID().uuidString
        controllerA.beginSession(
            dictationID: idA,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: "https://docs.example.com/1",
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(
                for: fieldA,
                baselineValue: "",
                anchorLocation: 0,
                bundleID: "com.apple.Safari",
                browserURL: "https://docs.example.com/1"
            )
        )
        controllerA.applyPartial("Draft", dictationID: idA, pasteManager: pasteManager)
        fieldA.documentURL = "https://docs.example.com/2"
        controllerA.markRefining(dictationID: idA)
        let commitA = await controllerA.commitFinalText(
            dictationID: idA,
            deliveryText: "Draft final.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: "https://docs.example.com/1",
            stopDeliveryTarget: timedOutStopTarget,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .abortedAfterPartialInFieldWrite = commitA else {
            return XCTFail("Expected abort after in-place navigation before markRefining, got \(commitA)")
        }
        XCTAssertEqual(fieldA.value, "Draft")

        // B. In-place navigation between markRefining and commitFinalText must also abort.
        let fieldB = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2001)
        fieldB.documentURL = "https://docs.example.com/1"
        let controllerB = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: fieldB.makeBridge())
        let idB = UUID().uuidString
        controllerB.beginSession(
            dictationID: idB,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: "https://docs.example.com/1",
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(
                for: fieldB,
                baselineValue: "",
                anchorLocation: 0,
                bundleID: "com.apple.Safari",
                browserURL: "https://docs.example.com/1"
            )
        )
        controllerB.applyPartial("Draft", dictationID: idB, pasteManager: pasteManager)
        controllerB.markRefining(dictationID: idB)
        fieldB.documentURL = "https://docs.example.com/2"
        let commitB = await controllerB.commitFinalText(
            dictationID: idB,
            deliveryText: "Draft final.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: "https://docs.example.com/1",
            stopDeliveryTarget: timedOutStopTarget,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .abortedAfterPartialInFieldWrite = commitB else {
            return XCTFail("Expected abort after in-place navigation before commit, got \(commitB)")
        }
        XCTAssertEqual(fieldB.value, "Draft")

        // C. Unchanged document URL commits in-field even with timed-out stop handles.
        let fieldC = SimulatedAXField(value: "", cursorLocation: 0, pid: 4242, windowID: 1001, fieldID: 2001)
        fieldC.documentURL = "https://docs.example.com/1"
        let controllerC = LiveFieldStreamingController(overlay: MockOverlayPresenter(), axBridge: fieldC.makeBridge())
        let idC = UUID().uuidString
        controllerC.beginSession(
            dictationID: idC,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: "https://docs.example.com/1",
            deliveryMode: .automatic,
            pasteManager: pasteManager,
            pinnedDisplayId: { nil },
            axContextOverride: makeContext(
                for: fieldC,
                baselineValue: "",
                anchorLocation: 0,
                bundleID: "com.apple.Safari",
                browserURL: "https://docs.example.com/1"
            )
        )
        controllerC.applyPartial("Draft", dictationID: idC, pasteManager: pasteManager)
        controllerC.markRefining(dictationID: idC)
        let commitC = await controllerC.commitFinalText(
            dictationID: idC,
            deliveryText: "Draft final.",
            targetApplication: nil,
            windowTitle: nil,
            browserURL: "https://docs.example.com/1",
            stopDeliveryTarget: timedOutStopTarget,
            isSelectionTransform: false,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            pasteManager: pasteManager
        )
        guard case .deliveredInField(let outcomeC) = commitC else {
            return XCTFail("Expected in-field commit when live document URL stayed unchanged, got \(commitC)")
        }
        XCTAssertTrue(outcomeC.delivered)
        XCTAssertEqual(fieldC.value, "Draft final.")
    }

    func testCandidateDiscoveryAppliesMessagingTimeoutBeforeFirstReadOnEveryElement() throws {
        enum Operation {
            case timeout(String, Float)
            case read(String, String)
        }

        let (pasteManager, pasteboard) = makeIsolatedPasteManager()
        defer { pasteboard.releaseGlobally() }

        let focused = AXUIElementCreateApplication(5001)
        let child = AXUIElementCreateApplication(5002)
        let grandchild = AXUIElementCreateApplication(5003)
        let parent = AXUIElementCreateApplication(5004)
        let grandparent = AXUIElementCreateApplication(5005)

        let labelsByHash: [CFHashCode: String] = [
            CFHash(focused): "focused",
            CFHash(child): "child",
            CFHash(grandchild): "grandchild",
            CFHash(parent): "parent",
            CFHash(grandparent): "grandparent",
        ]

        var ops: [Operation] = []
        pasteManager.accessibilityDiscoveryHooks = .init(
            setTimeout: { element, timeout in
                let label = labelsByHash[CFHash(element)] ?? "unknown"
                ops.append(.timeout(label, timeout))
            },
            copyElement: { element, attr in
                let label = labelsByHash[CFHash(element)] ?? "unknown"
                ops.append(.read(label, attr))
                if attr == (kAXParentAttribute as String) {
                    if CFEqual(element, focused) { return parent }
                    if CFEqual(element, parent) { return grandparent }
                }
                return nil
            },
            copyElementArray: { element, attr in
                let label = labelsByHash[CFHash(element)] ?? "unknown"
                ops.append(.read(label, attr))
                if attr == (kAXChildrenAttribute as String) {
                    if CFEqual(element, focused) { return [child] }
                    if CFEqual(element, child) { return [grandchild] }
                }
                return []
            },
            copyString: { element, attr in
                let label = labelsByHash[CFHash(element)] ?? "unknown"
                ops.append(.read(label, attr))
                if attr == (kAXRoleAttribute as String) {
                    return kAXTextAreaRole
                }
                return nil
            },
            copySelectedRange: { element in
                let label = labelsByHash[CFHash(element)] ?? "unknown"
                ops.append(.read(label, kAXSelectedTextRangeAttribute as String))
                return CFRange(location: 0, length: 0)
            },
            isSettable: { element, attr in
                let label = labelsByHash[CFHash(element)] ?? "unknown"
                ops.append(.read(label, "isSettable:\(attr)"))
                return true
            }
        )

        let discovered = pasteManager.discoverInsertionCandidateElementsForTesting(
            startingAt: focused,
            messagingTimeout: PasteManager.liveStreamingAXTimeoutSeconds
        )
        XCTAssertEqual(discovered.count, 5)

        for expectedLabel in ["focused", "child", "grandchild", "parent", "grandparent"] {
            let firstTimeoutIndex = ops.firstIndex { op in
                if case .timeout(expectedLabel, let seconds) = op {
                    return abs(seconds - PasteManager.liveStreamingAXTimeoutSeconds) < 0.001
                }
                return false
            }
            let firstReadIndex = ops.firstIndex { op in
                if case .read(expectedLabel, _) = op {
                    return true
                }
                return false
            }
            let timeoutIdx = try XCTUnwrap(
                firstTimeoutIndex,
                "Missing timeout before reads for \(expectedLabel)"
            )
            let readIdx = try XCTUnwrap(
                firstReadIndex,
                "Expected AX reads for \(expectedLabel)"
            )
            XCTAssertLessThan(
                timeoutIdx,
                readIdx,
                "Messaging timeout must be set before first AX read on \(expectedLabel)"
            )
        }
    }
}
