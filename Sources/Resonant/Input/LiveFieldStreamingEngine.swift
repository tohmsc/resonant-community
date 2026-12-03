import AppKit
import ApplicationServices
import CryptoKit
import Foundation
import os

/// Minimal UTF-16 diff between two provisional strings, keeping surrogate pairs
/// (such as emoji) intact so Accessibility range edits never split code points.
enum LiveFieldTextDiff {
    struct Edit: Equatable, Sendable {
        let replaceUTF16Range: NSRange
        let replacement: String
    }

    static func diff(from previous: String, to next: String) -> Edit? {
        guard previous != next else { return nil }
        let prevUnits = Array(previous.utf16)
        let nextUnits = Array(next.utf16)

        var prefix = 0
        let minCount = min(prevUnits.count, nextUnits.count)
        while prefix < minCount, prevUnits[prefix] == nextUnits[prefix] {
            prefix += 1
        }
        // Never leave the shared prefix ending on the leading half of a surrogate pair.
        if prefix > 0, isHighSurrogate(prevUnits[prefix - 1]) {
            prefix -= 1
        }

        var suffix = 0
        let maxSuffix = min(prevUnits.count - prefix, nextUnits.count - prefix)
        while suffix < maxSuffix,
              prevUnits[prevUnits.count - 1 - suffix] == nextUnits[nextUnits.count - 1 - suffix] {
            suffix += 1
        }
        // Never leave the shared suffix starting on the trailing half of a surrogate pair.
        if suffix > 0 {
            let prevSuffixStart = prevUnits.count - suffix
            let nextSuffixStart = nextUnits.count - suffix
            if isLowSurrogate(prevUnits[prevSuffixStart]) || isLowSurrogate(nextUnits[nextSuffixStart]) {
                suffix -= 1
            }
        }

        let replacementUnits = nextUnits[prefix..<(nextUnits.count - suffix)]
        let replacement = String(decoding: replacementUnits, as: UTF16.self)
        return Edit(
            replaceUTF16Range: NSRange(location: prefix, length: prevUnits.count - prefix - suffix),
            replacement: replacement
        )
    }

    private static func isHighSurrogate(_ unit: UTF16.CodeUnit) -> Bool {
        (0xD800...0xDBFF).contains(unit)
    }

    private static func isLowSurrogate(_ unit: UTF16.CodeUnit) -> Bool {
        (0xDC00...0xDFFF).contains(unit)
    }
}

/// Cryptographic integrity guard around the in-field live-streamed span.
/// Only hashes of text outside the streamed region are kept.
struct LiveFieldSpanAnchor: Sendable, Equatable {
    let anchorUTF16Location: Int
    let prefixUTF16Length: Int
    let suffixUTF16Length: Int
    private let prefixDigest: Data
    private let suffixDigest: Data

    init(baselineValue: String, anchorUTF16Location: Int) {
        let nsBaseline = baselineValue as NSString
        let clampedAnchor = max(0, min(anchorUTF16Location, nsBaseline.length))
        let prefix = clampedAnchor > 0 ? nsBaseline.substring(to: clampedAnchor) : ""
        let suffix = clampedAnchor < nsBaseline.length ? nsBaseline.substring(from: clampedAnchor) : ""
        self.anchorUTF16Location = clampedAnchor
        self.prefixUTF16Length = clampedAnchor
        self.suffixUTF16Length = nsBaseline.length - clampedAnchor
        self.prefixDigest = Self.digest(prefix)
        self.suffixDigest = Self.digest(suffix)
    }

    func verifyIntact(fieldValue: String, expectedStreamedText: String) -> Bool {
        let nsField = fieldValue as NSString
        let expectedUTF16Length = (expectedStreamedText as NSString).length
        guard nsField.length == prefixUTF16Length + expectedUTF16Length + suffixUTF16Length else {
            return false
        }
        let prefix = prefixUTF16Length > 0 ? nsField.substring(to: prefixUTF16Length) : ""
        let suffix = suffixUTF16Length > 0 ? nsField.substring(from: nsField.length - suffixUTF16Length) : ""
        guard Self.digest(prefix) == prefixDigest,
              Self.digest(suffix) == suffixDigest else {
            return false
        }
        let middle = expectedUTF16Length > 0
            ? nsField.substring(with: NSRange(location: prefixUTF16Length, length: expectedUTF16Length))
            : ""
        return middle == expectedStreamedText
    }

    private static func digest(_ value: String) -> Data {
        Data(SHA256.hash(data: Data(value.utf8)))
    }
}

/// Injectable Accessibility & frontmost-PID bridge so unit tests can exercise
/// every live in-field edit, probe, detach, revert, and swap deterministically.
struct LiveFieldAXBridge {
    var frontmostPID: @MainActor () -> pid_t?
    var focusedWindow: @MainActor (pid_t) -> AXUIElement?
    var focusedElement: @MainActor (pid_t) -> AXUIElement?
    var documentURL: @MainActor (AXUIElement) -> String?
    var readValue: @MainActor (AXUIElement) -> String?
    var readSelectedRange: @MainActor (AXUIElement) -> CFRange?
    var setSelectedRange: @MainActor (AXUIElement, CFRange) -> Bool
    var setSelectedText: @MainActor (AXUIElement, String) -> Bool
    var sleep: @MainActor (Duration) async -> Void

    static let liveStreamingAXTimeoutSeconds: Float = 0.25

    static let live = LiveFieldAXBridge(
        frontmostPID: {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        },
        focusedWindow: { pid in
            Self.copyAXElementAttribute(pid: pid, attribute: kAXFocusedWindowAttribute as CFString)
        },
        focusedElement: { pid in
            Self.copyAXElementAttribute(pid: pid, attribute: kAXFocusedUIElementAttribute as CFString)
        },
        documentURL: { window in
            AXUIElementSetMessagingTimeout(window, liveStreamingAXTimeoutSeconds)
            var value: AnyObject?
            guard AXUIElementCopyAttributeValue(window, kAXDocumentAttribute as CFString, &value) == .success else {
                return nil
            }
            return value as? String
        },
        readValue: { element in
            var value: AnyObject?
            guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value) == .success else {
                return nil
            }
            return value as? String
        },
        readSelectedRange: { element in
            var raw: AnyObject?
            guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &raw) == .success,
                  let raw,
                  CFGetTypeID(raw) == AXValueGetTypeID() else {
                return nil
            }
            let axValue = raw as! AXValue
            guard AXValueGetType(axValue) == .cfRange else {
                return nil
            }
            var range = CFRange()
            guard AXValueGetValue(axValue, .cfRange, &range) else {
                return nil
            }
            return range
        },
        setSelectedRange: { element, range in
            var mutableRange = range
            guard let rangeValue = AXValueCreate(.cfRange, &mutableRange) else {
                return false
            }
            return AXUIElementSetAttributeValue(
                element,
                kAXSelectedTextRangeAttribute as CFString,
                rangeValue
            ) == .success
        },
        setSelectedText: { element, text in
            AXUIElementSetAttributeValue(
                element,
                kAXSelectedTextAttribute as CFString,
                text as CFTypeRef
            ) == .success
        },
        sleep: { duration in
            try? await Task.sleep(for: duration)
        }
    )

    private static func copyAXElementAttribute(pid: pid_t, attribute: CFString) -> AXUIElement? {
        let axApp = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(axApp, liveStreamingAXTimeoutSeconds)
        var raw: AnyObject?
        guard AXUIElementCopyAttributeValue(axApp, attribute, &raw) == .success,
              let raw,
              CFGetTypeID(raw) == AXUIElementGetTypeID() else {
            return nil
        }
        return (raw as! AXUIElement)
    }
}

/// Coordinates adaptive two-tier live dictation streaming:
/// - **Tier 1 (`inField`)**: writes incremental UTF-16 range updates directly into
///   writable native macOS / WKWebView fields and atomically swaps in the
///   polished final text when dictation finishes.
/// - **Tier 2 (`cursorOverlay`)**: tracks the live caret with a click-through
///   pill everywhere else (or upon silent AX rejection), then delegates final
///   insertion to `PasteManager.deliverWithOutcome`.
@MainActor
final class LiveFieldStreamingController {
    enum CommitResult {
        case deliveredInField(PasteManager.DeliveryOutcome)
        case abortedAfterPartialInFieldWrite(PasteManager.DeliveryOutcome)
        case cancelledDuringCommit(PasteManager.DeliveryOutcome)
        case fallthroughToStandardDelivery
    }

    private struct PendingWrite {
        let text: String
        let isFirstWrite: Bool
        let needsCaretParkAtEnd: Bool
        let postEditCaretUTF16Location: Int
        let task: Task<Void, Never>
    }

    private struct PendingWriteRollback {
        let text: String
        let isFirstWrite: Bool
        let expectedCaret: Int
        let spanEndCaret: Int
    }

    private struct InFieldState {
        let dictationID: String
        let generation: UInt64
        let context: PasteManager.LiveStreamingAXContext
        let spanAnchor: LiveFieldSpanAnchor
        var verifiedStreamedText: String = ""
        var expectedCaretUTF16Location: Int
        var latestRawPartial: String = ""
        var coalescedNextPartial: String?
        var pendingWrite: PendingWrite?
        var hasVerifiedFirstWrite = false
        var usesAsyncAXReadback = false
        var didWriteAnyText = false
        var stopFocusMatched: Bool? = nil
        var loggedFirstPartial = false

        init(
            dictationID: String,
            generation: UInt64,
            context: PasteManager.LiveStreamingAXContext,
            spanAnchor: LiveFieldSpanAnchor
        ) {
            self.dictationID = dictationID
            self.generation = generation
            self.context = context
            self.spanAnchor = spanAnchor
            self.expectedCaretUTF16Location = spanAnchor.anchorUTF16Location
        }
    }

    private struct OverlayState {
        let dictationID: String
        var latestRawPartial: String = ""
        var loggedFirstPartial = false
    }

    private struct DetachedState {
        let dictationID: String
    }

    private struct CommittingState {
        let dictationID: String
        let generation: UInt64
        let wasOverlay: Bool
        var finalTextLanded: Bool = false
        var rollbackContext: PasteManager.LiveStreamingAXContext?
        var rollbackAnchor: LiveFieldSpanAnchor?
        var rollbackSpanText: String?
        var rollbackExpectedCaret: Int?
        var rollbackPendingWriteText: String?
        var rollbackPendingIsFirstWrite: Bool = false
        var rollbackPendingExpectedCaret: Int?
        var rollbackPendingSpanEndCaret: Int?
        var rollbackUsesAsync: Bool = false
    }

    private enum Mode {
        case idle
        case inField(InFieldState)
        case cursorOverlay(OverlayState)
        case detachedAfterInFieldWrite(DetachedState)
        case committing(CommittingState)
    }

    private static let log = Logger.resonant("LiveFieldStreaming")

    private let overlay: any LiveFieldOverlayPresenter
    private let axBridge: LiveFieldAXBridge
    private let firstWriteProbeDelay: Duration
    private let asyncWriteSettleDelay: Duration
    private var mode: Mode = .idle
    private var generation: UInt64 = 0
    private var pinnedDisplayIdProvider: (() -> Int?)?
    private var pendingCleanupTask: Task<Void, Never>?

    init(
        overlay: any LiveFieldOverlayPresenter,
        axBridge: LiveFieldAXBridge = .live,
        firstWriteProbeDelay: Duration = .milliseconds(60),
        asyncWriteSettleDelay: Duration = .milliseconds(40)
    ) {
        self.overlay = overlay
        self.axBridge = axBridge
        self.firstWriteProbeDelay = firstWriteProbeDelay
        self.asyncWriteSettleDelay = asyncWriteSettleDelay
    }

    var activeDictationID: String? {
        switch mode {
        case .idle:
            return nil
        case .inField(let state):
            return state.dictationID
        case .cursorOverlay(let state):
            return state.dictationID
        case .detachedAfterInFieldWrite(let state):
            return state.dictationID
        case .committing(let state):
            return state.dictationID
        }
    }

    var activeTierDescription: String {
        switch mode {
        case .idle:
            return "idle"
        case .inField:
            return "in_field"
        case .cursorOverlay:
            return "cursor_overlay"
        case .detachedAfterInFieldWrite:
            return "detached"
        case .committing:
            return "committing"
        }
    }

    func isActive(for dictationID: String?) -> Bool {
        guard let dictationID, let current = activeDictationID else { return false }
        return current == dictationID
    }

    func waitForPendingCleanupForTesting() async {
        await pendingCleanupTask?.value
    }

    var hasPendingWriteForTesting: Bool {
        if case .inField(let state) = mode {
            return state.pendingWrite != nil
        }
        return false
    }

    static func formattedStreamText(
        _ rawPartial: String,
        isSingleLine: Bool,
        cursorContext: SmartInsertionSpacing.CursorContext
    ) -> String? {
        let collapsed = normalizeWhitespaceIfNeeded(
            rawPartial.trimmingCharacters(in: .whitespacesAndNewlines),
            isSingleLine: isSingleLine
        )
        guard !collapsed.isEmpty else { return nil }
        return SmartInsertionSpacing.adjustedText(collapsed, context: cursorContext)
    }

    static func stopTargetMatchesStarting(
        starting: PasteManager.DeliveryTarget,
        expectedPID: pid_t,
        stop: PasteManager.DeliveryTarget,
        liveStopFocusMatched: Bool? = nil
    ) -> Bool {
        guard stop.focus != .unsuitable else { return false }
        guard liveStopFocusMatched != false else { return false }
        if let stopPID = stop.application?.processIdentifier {
            guard stopPID == expectedPID else { return false }
        } else if starting.application != nil {
            return false
        }
        if let startWindow = starting.window {
            if let stopWindow = stop.window {
                guard CFEqual(startWindow, stopWindow) else { return false }
            } else {
                guard liveStopFocusMatched == true else { return false }
            }
        }
        if let startField = starting.field {
            if let stopField = stop.field {
                guard CFEqual(startField, stopField) else { return false }
            } else {
                guard liveStopFocusMatched == true else { return false }
            }
        }
        if let startURL = starting.browserURL {
            if let stopURL = stop.browserURL {
                guard startURL == stopURL else { return false }
            } else {
                guard liveStopFocusMatched == true else { return false }
            }
        }
        return true
    }

    private static func normalizeWhitespaceIfNeeded(_ text: String, isSingleLine: Bool) -> String {
        guard isSingleLine else { return text }
        return text
            .replacingOccurrences(of: #"[\r\n\t]+"#, with: " ", options: .regularExpression)
            .replacingOccurrences(of: #" {2,}"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func beginSession(
        dictationID: String,
        targetApplication: NSRunningApplication?,
        windowTitle: String?,
        browserURL: String?,
        deliveryMode: PasteDeliveryMode,
        pasteManager: PasteManager,
        pinnedDisplayId: @escaping @MainActor () -> Int?,
        allowsInFieldAX: Bool = true,
        axContextOverride: PasteManager.LiveStreamingAXContext? = nil
    ) {
        cancelSession(dictationID: nil)
        pendingCleanupTask?.cancel()
        pendingCleanupTask = nil
        generation &+= 1
        pinnedDisplayIdProvider = pinnedDisplayId

        let axContext: PasteManager.LiveStreamingAXContext?
        if let axContextOverride {
            axContext = allowsInFieldAX ? axContextOverride : nil
        } else if allowsInFieldAX {
            axContext = pasteManager.prepareLiveStreamingAXContext(
                for: targetApplication,
                bundleID: targetApplication?.bundleIdentifier,
                windowTitle: windowTitle,
                browserURL: browserURL,
                deliveryMode: deliveryMode
            )
        } else {
            axContext = nil
        }

        if let axContext {
            let anchor = LiveFieldSpanAnchor(
                baselineValue: axContext.baselineValue,
                anchorUTF16Location: axContext.anchorUTF16Location
            )
            mode = .inField(
                InFieldState(
                    dictationID: dictationID,
                    generation: generation,
                    context: axContext,
                    spanAnchor: anchor
                )
            )
            Self.log.info(
                "beginSession tier=in_field bundle=\(axContext.bundleID ?? "nil", privacy: .public) baselineLen=\((axContext.baselineValue as NSString).length, privacy: .public) anchor=\(axContext.anchorUTF16Location, privacy: .public)"
            )
        } else {
            mode = .cursorOverlay(OverlayState(dictationID: dictationID))
            overlay.begin(pinnedDisplayId: pinnedDisplayId)
            Self.log.info(
                "beginSession tier=cursor_overlay bundle=\(targetApplication?.bundleIdentifier ?? "nil", privacy: .public) allowsInFieldAX=\(allowsInFieldAX, privacy: .public)"
            )
        }
    }

    func applyPartial(_ rawPartial: String, dictationID: String?, pasteManager: PasteManager) {
        guard isActive(for: dictationID) else { return }
        let trimmed = rawPartial.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        switch mode {
        case .idle, .detachedAfterInFieldWrite, .committing:
            return
        case .cursorOverlay(var overlayState):
            if !overlayState.loggedFirstPartial {
                overlayState.loggedFirstPartial = true
                Self.log.info("first_partial tier=cursor_overlay rawLen=\((trimmed as NSString).length, privacy: .public)")
            }
            overlayState.latestRawPartial = trimmed
            mode = .cursorOverlay(overlayState)
            overlay.updateText(trimmed)
        case .inField(var state):
            if !state.loggedFirstPartial {
                state.loggedFirstPartial = true
                Self.log.info("first_partial tier=in_field rawLen=\((trimmed as NSString).length, privacy: .public)")
            }
            state.latestRawPartial = trimmed
            if state.pendingWrite != nil {
                state.coalescedNextPartial = trimmed
                mode = .inField(state)
                return
            }

            let verification = verifyFieldStateWithReason(for: state)
            guard verification.value != nil else {
                Self.log.info("applyPartial verification failed reason=\(verification.failureReason ?? "unknown", privacy: .public)")
                handleInFieldFailureOrDivergence(state: state, rawPartial: trimmed)
                return
            }

            guard let nextText = Self.formattedStreamText(
                trimmed,
                isSingleLine: state.context.isSingleLine,
                cursorContext: state.context.smartSpacingContext
            ) else {
                mode = .inField(state)
                return
            }

            guard let edit = LiveFieldTextDiff.diff(from: state.verifiedStreamedText, to: nextText) else {
                mode = .inField(state)
                return
            }

            let editResult = applyAXEdit(
                edit,
                in: state.context.element,
                anchorUTF16Location: state.spanAnchor.anchorUTF16Location,
                expectedCaretUTF16Location: state.expectedCaretUTF16Location,
                nextLengthUTF16: (nextText as NSString).length
            )
            guard editResult.applied else {
                Self.log.info("applyPartial edit rejected isFirst=\(!state.hasVerifiedFirstWrite, privacy: .public)")
                handleInFieldFailureOrDivergence(state: state, rawPartial: trimmed)
                return
            }

            let afterValue = axBridge.readValue(state.context.element)
            if let afterValue,
               state.spanAnchor.verifyIntact(fieldValue: afterValue, expectedStreamedText: nextText) {
                let isFirstVerified = !state.hasVerifiedFirstWrite
                if isFirstVerified {
                    Self.log.info("first_write_verified len=\((nextText as NSString).length, privacy: .public) async=false")
                    if state.context.deliveryMode == .automatic {
                        pasteManager.recordLiveStreamingAXObservation(
                            .accessibilityWriteLanded,
                            bundleID: state.context.bundleID,
                            browserURL: state.context.browserURL
                        )
                    }
                }
                let spanEndCaret = state.spanAnchor.anchorUTF16Location + (nextText as NSString).length
                guard let parkedCaret = verifyAndParkCaretAfterWrite(
                    element: state.context.element,
                    spanEndCaret: spanEndCaret,
                    postEditCaret: editResult.postEditCaretUTF16Location,
                    needsPark: editResult.needsCaretParkAtEnd
                ) else {
                    Self.log.info("applyPartial detached reason=caret_park_failed bundle=\(state.context.bundleID ?? "nil", privacy: .public)")
                    mode = .detachedAfterInFieldWrite(DetachedState(dictationID: state.dictationID))
                    return
                }
                state.verifiedStreamedText = nextText
                state.expectedCaretUTF16Location = parkedCaret
                state.hasVerifiedFirstWrite = true
                state.didWriteAnyText = true
                mode = .inField(state)
                return
            }

            if !state.hasVerifiedFirstWrite {
                let probeGeneration = state.generation
                let settleTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.axBridge.sleep(self.firstWriteProbeDelay)
                    guard !Task.isCancelled else { return }
                    self.settlePendingWrite(
                        expectedGeneration: probeGeneration,
                        pasteManager: pasteManager
                    )
                }
                state.pendingWrite = PendingWrite(
                    text: nextText,
                    isFirstWrite: true,
                    needsCaretParkAtEnd: editResult.needsCaretParkAtEnd,
                    postEditCaretUTF16Location: editResult.postEditCaretUTF16Location,
                    task: settleTask
                )
                Self.log.info("pending_write_scheduled isFirst=true len=\((nextText as NSString).length, privacy: .public)")
                mode = .inField(state)
                return
            }

            // Targets may report the prior verified text right after an accepted write
            // (including transitions into async AX readback after a synchronous first write);
            // wait briefly for flush instead of detaching immediately.
            if let afterValue,
               state.spanAnchor.verifyIntact(fieldValue: afterValue, expectedStreamedText: state.verifiedStreamedText) {
                let writeGeneration = state.generation
                let settleTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.axBridge.sleep(self.asyncWriteSettleDelay)
                    guard !Task.isCancelled else { return }
                    self.settlePendingWrite(
                        expectedGeneration: writeGeneration,
                        pasteManager: pasteManager
                    )
                }
                state.pendingWrite = PendingWrite(
                    text: nextText,
                    isFirstWrite: false,
                    needsCaretParkAtEnd: editResult.needsCaretParkAtEnd,
                    postEditCaretUTF16Location: editResult.postEditCaretUTF16Location,
                    task: settleTask
                )
                Self.log.info("pending_write_scheduled isFirst=false len=\((nextText as NSString).length, privacy: .public)")
                mode = .inField(state)
                return
            }

            Self.log.info("applyPartial detached reason=post_write_value_mismatch afterReadNil=\(afterValue == nil, privacy: .public)")
            mode = .detachedAfterInFieldWrite(DetachedState(dictationID: state.dictationID))
        }
    }

    func downgradeToOverlayForSelectionTransform(dictationID: String?) {
        guard isActive(for: dictationID) else { return }
        guard case .inField(var state) = mode else { return }
        let pending = state.pendingWrite
        pending?.task.cancel()
        state.pendingWrite = nil

        if !state.didWriteAnyText && pending == nil {
            downgradeStateToOverlay(state: state)
            return
        }

        if let pending {
            if isTargetFocused(for: state.context),
               let currentValue = axBridge.readValue(state.context.element),
               state.spanAnchor.verifyIntact(fieldValue: currentValue, expectedStreamedText: pending.text) {
                let reverted = revertLiveSpanSync(
                    spanText: pending.text,
                    expectedCaretUTF16Location: pending.postEditCaretUTF16Location,
                    in: state.context,
                    spanAnchor: state.spanAnchor
                )
                if reverted {
                    downgradeStateToOverlay(state: state)
                } else {
                    mode = .detachedAfterInFieldWrite(DetachedState(dictationID: state.dictationID))
                }
            } else {
                // Pending write is still in flight or diverged; keep ownership so commit
                // never double-pastes over an unresolved write.
                mode = .detachedAfterInFieldWrite(DetachedState(dictationID: state.dictationID))
            }
            return
        }

        let reverted = revertLiveSpanSync(
            spanText: state.verifiedStreamedText,
            expectedCaretUTF16Location: state.expectedCaretUTF16Location,
            in: state.context,
            spanAnchor: state.spanAnchor
        )
        if reverted {
            downgradeStateToOverlay(state: state)
        } else {
            mode = .detachedAfterInFieldWrite(DetachedState(dictationID: state.dictationID))
        }
    }

    func handleStreamingSettingDisabled() {
        switch mode {
        case .idle, .committing, .detachedAfterInFieldWrite:
            // Preserve ownership of any committing or already-detached recovery session.
            return
        case .cursorOverlay:
            generation &+= 1
            mode = .idle
            overlay.hide(animated: false)
        case .inField(var state):
            let pending = state.pendingWrite
            pending?.task.cancel()
            state.pendingWrite = nil
            generation &+= 1

            if !state.didWriteAnyText && pending == nil {
                mode = .idle
                return
            }

            if let pending {
                if isTargetFocused(for: state.context),
                   let currentValue = axBridge.readValue(state.context.element),
                   state.spanAnchor.verifyIntact(fieldValue: currentValue, expectedStreamedText: pending.text),
                   revertLiveSpanSync(
                       spanText: pending.text,
                       expectedCaretUTF16Location: pending.postEditCaretUTF16Location,
                       in: state.context,
                       spanAnchor: state.spanAnchor
                   ) {
                    mode = .idle
                    return
                }
                mode = .detachedAfterInFieldWrite(DetachedState(dictationID: state.dictationID))
                return
            }

            if revertLiveSpanSync(
                spanText: state.verifiedStreamedText,
                expectedCaretUTF16Location: state.expectedCaretUTF16Location,
                in: state.context,
                spanAnchor: state.spanAnchor
            ) {
                mode = .idle
            } else {
                mode = .detachedAfterInFieldWrite(DetachedState(dictationID: state.dictationID))
            }
        }
    }

    func markRefining(dictationID: String?) {
        guard isActive(for: dictationID) else { return }
        switch mode {
        case .cursorOverlay:
            overlay.markRefining()
        case .inField(var state):
            let matched = isTargetFocused(for: state.context)
            state.stopFocusMatched = matched
            mode = .inField(state)
            Self.log.info("markRefining in_field stopFocusMatched=\(matched, privacy: .public)")
        case .idle, .detachedAfterInFieldWrite, .committing:
            break
        }
    }

    func cancelSession(dictationID: String?) {
        if case .idle = mode { return }
        guard dictationID == nil || isActive(for: dictationID) else { return }

        pendingCleanupTask?.cancel()
        pendingCleanupTask = nil

        let previousMode = mode
        generation &+= 1
        let cleanupGeneration = generation
        mode = .idle

        let shouldHideOverlay: Bool
        switch previousMode {
        case .cursorOverlay:
            shouldHideOverlay = true
        case .committing(let committing):
            shouldHideOverlay = committing.wasOverlay
        case .idle, .inField, .detachedAfterInFieldWrite:
            shouldHideOverlay = false
        }
        if shouldHideOverlay {
            overlay.hide(animated: false)
        }

        switch previousMode {
        case .idle, .cursorOverlay, .detachedAfterInFieldWrite:
            break

        case .inField(let state):
            state.pendingWrite?.task.cancel()
            let pendingRollback = state.pendingWrite.map {
                PendingWriteRollback(
                    text: $0.text,
                    isFirstWrite: $0.isFirstWrite,
                    expectedCaret: $0.postEditCaretUTF16Location,
                    spanEndCaret: state.spanAnchor.anchorUTF16Location + ($0.text as NSString).length
                )
            }
            scheduleOrRunCancelRevert(
                context: state.context,
                spanAnchor: state.spanAnchor,
                verifiedSpanText: state.didWriteAnyText ? state.verifiedStreamedText : nil,
                verifiedExpectedCaret: state.expectedCaretUTF16Location,
                pendingWriteRollback: pendingRollback,
                usesAsync: state.usesAsyncAXReadback,
                cleanupGeneration: cleanupGeneration
            )

        case .committing(let committing):
            guard !committing.finalTextLanded,
                  let context = committing.rollbackContext,
                  let spanAnchor = committing.rollbackAnchor else {
                break
            }
            let pendingRollback = committing.rollbackPendingWriteText.map {
                PendingWriteRollback(
                    text: $0,
                    isFirstWrite: committing.rollbackPendingIsFirstWrite,
                    expectedCaret: committing.rollbackPendingExpectedCaret ?? spanAnchor.anchorUTF16Location,
                    spanEndCaret: committing.rollbackPendingSpanEndCaret ?? (spanAnchor.anchorUTF16Location + ($0 as NSString).length)
                )
            }
            scheduleOrRunCancelRevert(
                context: context,
                spanAnchor: spanAnchor,
                verifiedSpanText: committing.rollbackSpanText,
                verifiedExpectedCaret: committing.rollbackExpectedCaret ?? spanAnchor.anchorUTF16Location,
                pendingWriteRollback: pendingRollback,
                usesAsync: committing.rollbackUsesAsync,
                cleanupGeneration: cleanupGeneration
            )
        }
    }

    func commitFinalText(
        dictationID: String?,
        deliveryText: String,
        targetApplication: NSRunningApplication?,
        windowTitle: String?,
        browserURL: String?,
        stopDeliveryTarget: PasteManager.DeliveryTarget? = nil,
        isSelectionTransform: Bool,
        copyToClipboard: Bool,
        autoPaste: Bool,
        autoSend: Bool,
        captureReceipt: Bool,
        pasteManager: PasteManager,
        onDispatch: (@MainActor () -> Void)? = nil
    ) async -> CommitResult {
        guard let dictationID, isActive(for: dictationID) else {
            return .fallthroughToStandardDelivery
        }
        if case .committing = mode {
            return .fallthroughToStandardDelivery
        }

        let currentMode = mode
        generation &+= 1
        let commitGeneration = generation
        let wasOverlay: Bool
        var initialCommitState: CommittingState
        switch currentMode {
        case .cursorOverlay:
            wasOverlay = true
            initialCommitState = CommittingState(
                dictationID: dictationID,
                generation: commitGeneration,
                wasOverlay: true
            )
        case .inField(let state):
            wasOverlay = false
            initialCommitState = CommittingState(
                dictationID: dictationID,
                generation: commitGeneration,
                wasOverlay: false,
                rollbackContext: state.context,
                rollbackAnchor: state.spanAnchor,
                rollbackSpanText: state.didWriteAnyText ? state.verifiedStreamedText : nil,
                rollbackExpectedCaret: state.expectedCaretUTF16Location,
                rollbackPendingWriteText: state.pendingWrite?.text,
                rollbackPendingIsFirstWrite: state.pendingWrite?.isFirstWrite ?? false,
                rollbackPendingExpectedCaret: state.pendingWrite?.postEditCaretUTF16Location,
                rollbackPendingSpanEndCaret: state.pendingWrite.map { state.spanAnchor.anchorUTF16Location + ($0.text as NSString).length },
                rollbackUsesAsync: state.usesAsyncAXReadback
            )
        case .idle, .detachedAfterInFieldWrite, .committing:
            wasOverlay = false
            initialCommitState = CommittingState(
                dictationID: dictationID,
                generation: commitGeneration,
                wasOverlay: false
            )
        }
        mode = .committing(initialCommitState)

        defer {
            if case .committing(let currentCommit) = mode,
               currentCommit.generation == commitGeneration {
                mode = .idle
                if wasOverlay {
                    overlay.hide(animated: true)
                }
            }
        }

        func stillOwnsCommit() -> Bool {
            guard !Task.isCancelled else { return false }
            if case .committing(let currentCommit) = mode {
                return currentCommit.generation == commitGeneration
            }
            return false
        }

        func cancelledOutcome(partiallyDelivered: Bool) -> CommitResult {
            .cancelledDuringCommit(
                PasteManager.DeliveryOutcome(
                    delivered: false,
                    sent: false,
                    partiallyDelivered: partiallyDelivered,
                    receipt: nil,
                    targetProcessIdentifier: targetApplication?.processIdentifier,
                    targetBundleIdentifier: targetApplication?.bundleIdentifier,
                    requestedText: deliveryText,
                    effectiveInsertedText: nil,
                    verification: .failed,
                    copiedToClipboard: false
                )
            )
        }

        switch currentMode {
        case .idle, .committing:
            return .fallthroughToStandardDelivery

        case .cursorOverlay:
            Self.log.info("commitFinalText fallthrough reason=cursor_overlay")
            return .fallthroughToStandardDelivery

        case .detachedAfterInFieldWrite:
            guard autoPaste else {
                Self.log.info("commitFinalText fallthrough reason=detached_auto_paste_off")
                return .fallthroughToStandardDelivery
            }
            Self.log.info("commitFinalText aborted reason=detached_after_in_field_write")
            let commitClipboardChangeCount = pasteManager.captureClipboardOwnershipChangeCount()
            let recovery = pasteManager.makePartialLiveStreamRecoveryOutcome(
                requestedText: deliveryText,
                recoveryText: deliveryText,
                targetApplication: targetApplication,
                bundleID: targetApplication?.bundleIdentifier,
                copyToClipboard: copyToClipboard,
                deliveryTarget: stopDeliveryTarget,
                expectedClipboardChangeCount: commitClipboardChangeCount
            )
            return .abortedAfterPartialInFieldWrite(recovery)

        case .inField(var state):
            let commitClipboardChangeCount = pasteManager.captureClipboardOwnershipChangeCount()
            let pending = state.pendingWrite
            state.pendingWrite = nil
            pending?.task.cancel()

            let normalizedDelivery = Self.normalizeWhitespaceIfNeeded(
                deliveryText,
                isSingleLine: state.context.isSingleLine
            )
            let smartSpacedFinal = SmartInsertionSpacing.adjustedText(
                normalizedDelivery,
                context: state.context.smartSpacingContext
            )
            let finalPlainText = PasteManager.effectiveInsertedPlainText(afterSmartSpacing: smartSpacedFinal)

            func partialRecoveryResult(
                transaction: PasteManager.LiveInFieldDeliveryTransaction? = nil
            ) -> CommitResult {
                .abortedAfterPartialInFieldWrite(
                    pasteManager.makePartialLiveStreamRecoveryOutcome(
                        requestedText: deliveryText,
                        recoveryText: smartSpacedFinal,
                        targetApplication: targetApplication,
                        bundleID: state.context.bundleID,
                        copyToClipboard: copyToClipboard,
                        transaction: transaction,
                        deliveryTarget: state.context.deliveryTarget,
                        expectedClipboardChangeCount: transaction == nil ? commitClipboardChangeCount : nil
                    )
                )
            }

            // Settle any in-flight write probe/flush before deciding whether text is in the field.
            if let pending {
                let alreadyLanded: Bool = {
                    guard let currentValue = axBridge.readValue(state.context.element) else { return false }
                    return state.spanAnchor.verifyIntact(fieldValue: currentValue, expectedStreamedText: pending.text)
                }()
                if !alreadyLanded {
                    await axBridge.sleep(pending.isFirstWrite ? firstWriteProbeDelay : asyncWriteSettleDelay)
                    guard stillOwnsCommit() else {
                        return cancelledOutcome(partiallyDelivered: state.didWriteAnyText || pending.isFirstWrite)
                    }
                }

                if let afterValue = axBridge.readValue(state.context.element),
                   state.spanAnchor.verifyIntact(fieldValue: afterValue, expectedStreamedText: pending.text) {
                    guard isTargetFocused(for: state.context) else {
                        return partialRecoveryResult()
                    }
                    if pending.isFirstWrite {
                        Self.log.info("first_write_verified len=\((pending.text as NSString).length, privacy: .public) async=commit")
                        if state.context.deliveryMode == .automatic {
                            pasteManager.recordLiveStreamingAXObservation(
                                .accessibilityWriteLanded,
                                bundleID: state.context.bundleID,
                                browserURL: state.context.browserURL
                            )
                        }
                    }
                    let spanEndCaret = state.spanAnchor.anchorUTF16Location + (pending.text as NSString).length
                    guard let parkedCaret = verifyAndParkCaretAfterWrite(
                        element: state.context.element,
                        spanEndCaret: spanEndCaret,
                        postEditCaret: pending.postEditCaretUTF16Location,
                        needsPark: pending.needsCaretParkAtEnd
                    ) else {
                        return partialRecoveryResult()
                    }
                    state.verifiedStreamedText = pending.text
                    state.hasVerifiedFirstWrite = true
                    state.usesAsyncAXReadback = true
                    state.didWriteAnyText = true
                    state.expectedCaretUTF16Location = parkedCaret
                    updateCommittingState(generation: commitGeneration) { committing in
                        committing.rollbackSpanText = state.verifiedStreamedText
                        committing.rollbackExpectedCaret = parkedCaret
                        committing.rollbackPendingWriteText = nil
                        committing.rollbackPendingExpectedCaret = nil
                        committing.rollbackPendingSpanEndCaret = nil
                        committing.rollbackUsesAsync = true
                    }
                } else if pending.isFirstWrite && isFieldVerifiedUntouchedBaseline(for: state) {
                    if state.context.deliveryMode == .automatic {
                        pasteManager.recordLiveStreamingAXObservation(
                            .accessibilityWriteIgnored,
                            bundleID: state.context.bundleID,
                            browserURL: state.context.browserURL
                        )
                    }
                    Self.log.info("commitFinalText fallthrough reason=first_write_ignored")
                    return .fallthroughToStandardDelivery
                } else {
                    Self.log.info("commitFinalText aborted reason=pending_write_unverified")
                    return partialRecoveryResult()
                }
            }

            // Nothing was ever written live into the field; let standard delivery
            // own the single-shot insertion (AX -> Cmd+V -> direct typing).
            guard state.didWriteAnyText, !state.verifiedStreamedText.isEmpty else {
                Self.log.info("commitFinalText fallthrough reason=never_wrote")
                return .fallthroughToStandardDelivery
            }

            func revertForStandardDelivery(reason: String, requireRevertSuccess: Bool) async -> CommitResult {
                let reverted = await revertLiveSpanVerified(
                    spanText: state.verifiedStreamedText,
                    expectedCaretUTF16Location: state.expectedCaretUTF16Location,
                    usesAsync: state.usesAsyncAXReadback,
                    in: state.context,
                    spanAnchor: state.spanAnchor,
                    stillOwns: stillOwnsCommit
                )
                guard stillOwnsCommit() else {
                    Self.log.info("commitFinalText cancelled reason=reverted_\(reason, privacy: .public)")
                    return cancelledOutcome(partiallyDelivered: !reverted)
                }
                if requireRevertSuccess && !reverted {
                    Self.log.info("commitFinalText aborted reason=\(reason, privacy: .public)_revert_failed")
                    return partialRecoveryResult()
                }
                Self.log.info("commitFinalText fallthrough reason=\(reason, privacy: .public)")
                return .fallthroughToStandardDelivery
            }

            if !autoPaste {
                return await revertForStandardDelivery(reason: "auto_paste_off", requireRevertSuccess: false)
            }

            if state.stopFocusMatched == false {
                Self.log.info("commitFinalText aborted reason=stop_focus_mismatch")
                return partialRecoveryResult()
            }

            if let stopDeliveryTarget,
               !Self.stopTargetMatchesStarting(
                   starting: state.context.deliveryTarget,
                   expectedPID: state.context.targetProcessIdentifier,
                   stop: stopDeliveryTarget,
                   liveStopFocusMatched: state.stopFocusMatched
               ) {
                Self.log.info("commitFinalText aborted reason=stop_target_mismatch")
                return partialRecoveryResult()
            }

            if isSelectionTransform || PasteManager.hasMarkdownLinks(deliveryText) {
                return await revertForStandardDelivery(reason: "standard_delivery_override", requireRevertSuccess: true)
            }

            guard !finalPlainText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return await revertForStandardDelivery(reason: "empty_final", requireRevertSuccess: true)
            }

            guard let transaction = pasteManager.beginLiveInFieldDeliveryTransaction(
                deliveryTarget: state.context.deliveryTarget,
                clipboardText: smartSpacedFinal,
                expectedClipboardChangeCount: commitClipboardChangeCount
            ) else {
                Self.log.info("commitFinalText aborted reason=transaction_failed")
                return .abortedAfterPartialInFieldWrite(
                    PasteManager.DeliveryOutcome(
                        delivered: false,
                        sent: false,
                        partiallyDelivered: true,
                        receipt: nil,
                        targetProcessIdentifier: targetApplication?.processIdentifier ?? state.context.targetProcessIdentifier,
                        targetBundleIdentifier: state.context.bundleID ?? targetApplication?.bundleIdentifier,
                        requestedText: deliveryText,
                        effectiveInsertedText: nil,
                        verification: .failed,
                        copiedToClipboard: false
                    )
                )
            }
            defer { transaction.end() }

            var verification = verifyFieldStateWithReason(for: state)
            if verification.value == nil && state.usesAsyncAXReadback {
                await axBridge.sleep(asyncWriteSettleDelay)
                guard stillOwnsCommit(), !pasteManager.isActiveDeliveryAbortedForSessionChange else {
                    Self.log.info("commitFinalText cancelled reason=pre_swap_wait")
                    return cancelledOutcome(partiallyDelivered: true)
                }
                verification = verifyFieldStateWithReason(for: state)
            }
            guard verification.value != nil else {
                Self.log.info("commitFinalText aborted reason=pre_swap_\(verification.failureReason ?? "unknown", privacy: .public)")
                return partialRecoveryResult(transaction: transaction)
            }

            var verifiedFinalCaretLocation = state.expectedCaretUTF16Location
            if let edit = LiveFieldTextDiff.diff(from: state.verifiedStreamedText, to: finalPlainText) {
                let editResult = applyAXEdit(
                    edit,
                    in: state.context.element,
                    anchorUTF16Location: state.spanAnchor.anchorUTF16Location,
                    expectedCaretUTF16Location: state.expectedCaretUTF16Location,
                    nextLengthUTF16: (finalPlainText as NSString).length
                )
                guard editResult.applied else {
                    Self.log.info("commitFinalText aborted reason=final_edit_failed")
                    return partialRecoveryResult(transaction: transaction)
                }

                let spanEndCaret = state.spanAnchor.anchorUTF16Location + (finalPlainText as NSString).length
                updateCommittingState(generation: commitGeneration) { committing in
                    committing.rollbackPendingWriteText = finalPlainText
                    committing.rollbackPendingIsFirstWrite = false
                    committing.rollbackPendingExpectedCaret = editResult.postEditCaretUTF16Location
                    committing.rollbackPendingSpanEndCaret = spanEndCaret
                    committing.rollbackUsesAsync = true
                }

                var verifiedFinal = false
                if let afterValue = axBridge.readValue(state.context.element),
                   state.spanAnchor.verifyIntact(fieldValue: afterValue, expectedStreamedText: finalPlainText) {
                    verifiedFinal = true
                } else {
                    // Allow async WKWebView AX flush before declaring mismatch.
                    await axBridge.sleep(asyncWriteSettleDelay)
                    guard stillOwnsCommit(), !pasteManager.isActiveDeliveryAbortedForSessionChange else {
                        Self.log.info("commitFinalText cancelled reason=final_readback_wait")
                        return cancelledOutcome(partiallyDelivered: true)
                    }
                    if let afterValue = axBridge.readValue(state.context.element),
                       state.spanAnchor.verifyIntact(fieldValue: afterValue, expectedStreamedText: finalPlainText) {
                        verifiedFinal = true
                    }
                }

                guard verifiedFinal, isTargetFocused(for: state.context) else {
                    Self.log.info("commitFinalText aborted reason=final_readback_or_focus_failed verified=\(verifiedFinal, privacy: .public)")
                    return partialRecoveryResult(transaction: transaction)
                }

                guard let finalCaretLocation = verifyAndParkCaretAfterWrite(
                    element: state.context.element,
                    spanEndCaret: spanEndCaret,
                    postEditCaret: editResult.postEditCaretUTF16Location,
                    needsPark: editResult.needsCaretParkAtEnd
                ) else {
                    Self.log.info("commitFinalText aborted reason=caret_park_failed")
                    return partialRecoveryResult(transaction: transaction)
                }
                verifiedFinalCaretLocation = finalCaretLocation
            }

            updateCommittingState(generation: commitGeneration) { committing in
                committing.finalTextLanded = true
            }

            guard stillOwnsCommit(), !pasteManager.isActiveDeliveryAbortedForSessionChange else {
                Self.log.info("commitFinalText cancelled reason=before_finalize")
                return cancelledOutcome(partiallyDelivered: false)
            }

            let streamContext = state.context
            let finalAnchor = state.spanAnchor
            let expectedFinalCaret = verifiedFinalCaretLocation
            let resolvedTargetApp = targetApplication ?? NSRunningApplication(
                processIdentifier: streamContext.targetProcessIdentifier
            )
            let outcome = await pasteManager.finalizeLiveInFieldDelivery(
                transaction: transaction,
                deliveryTarget: streamContext.deliveryTarget,
                baselineSnapshot: streamContext.baselineSnapshot,
                requestedText: deliveryText,
                effectivePlainText: finalPlainText,
                smartSpacedText: smartSpacedFinal,
                targetApplication: resolvedTargetApp,
                bundleID: streamContext.bundleID,
                windowTitle: windowTitle ?? streamContext.windowTitle,
                browserURL: browserURL ?? streamContext.browserURL,
                copyToClipboard: copyToClipboard,
                autoSend: autoSend,
                captureReceipt: captureReceipt,
                targetGuard: { [weak self] in
                    guard let self,
                          self.isTargetFocused(for: streamContext),
                          let currentValue = self.axBridge.readValue(streamContext.element),
                          finalAnchor.verifyIntact(fieldValue: currentValue, expectedStreamedText: finalPlainText),
                          let currentRange = self.axBridge.readSelectedRange(streamContext.element),
                          currentRange.length == 0,
                          currentRange.location == expectedFinalCaret else {
                        return false
                    }
                    return true
                },
                ownershipGuard: {
                    stillOwnsCommit()
                },
                onDispatch: onDispatch
            )
            Self.log.info("commitFinalText delivered_in_field delivered=\(outcome.delivered, privacy: .public) sent=\(outcome.sent, privacy: .public)")
            return .deliveredInField(outcome)
        }
    }

    func teardown() {
        cancelSession(dictationID: nil)
        pendingCleanupTask?.cancel()
        pendingCleanupTask = nil
        overlay.teardown()
    }

    // MARK: - Private helpers

    private func updateCommittingState(generation: UInt64, _ mutate: (inout CommittingState) -> Void) {
        guard case .committing(var current) = mode, current.generation == generation else { return }
        mutate(&current)
        mode = .committing(current)
    }

    private func settlePendingWrite(expectedGeneration: UInt64, pasteManager: PasteManager) {
        guard case .inField(var state) = mode,
              state.generation == expectedGeneration,
              let pending = state.pendingWrite else {
            return
        }
        state.pendingWrite = nil

        if let afterValue = axBridge.readValue(state.context.element),
           state.spanAnchor.verifyIntact(fieldValue: afterValue, expectedStreamedText: pending.text) {
            guard isTargetFocused(for: state.context) else {
                Self.log.info("settlePendingWrite detached reason=focus_lost")
                mode = .detachedAfterInFieldWrite(DetachedState(dictationID: state.dictationID))
                return
            }
            if pending.isFirstWrite {
                Self.log.info("first_write_verified len=\((pending.text as NSString).length, privacy: .public) async=true")
                if state.context.deliveryMode == .automatic {
                    pasteManager.recordLiveStreamingAXObservation(
                        .accessibilityWriteLanded,
                        bundleID: state.context.bundleID,
                        browserURL: state.context.browserURL
                    )
                }
            }
            let spanEndCaret = state.spanAnchor.anchorUTF16Location + (pending.text as NSString).length
            guard let parkedCaret = verifyAndParkCaretAfterWrite(
                element: state.context.element,
                spanEndCaret: spanEndCaret,
                postEditCaret: pending.postEditCaretUTF16Location,
                needsPark: pending.needsCaretParkAtEnd
            ) else {
                Self.log.info("settlePendingWrite detached reason=caret_park_failed")
                mode = .detachedAfterInFieldWrite(DetachedState(dictationID: state.dictationID))
                return
            }
            state.verifiedStreamedText = pending.text
            state.hasVerifiedFirstWrite = true
            state.usesAsyncAXReadback = true
            state.didWriteAnyText = true
            state.expectedCaretUTF16Location = parkedCaret
            let coalesced = state.coalescedNextPartial
            state.coalescedNextPartial = nil
            mode = .inField(state)

            if let coalesced {
                applyPartial(coalesced, dictationID: state.dictationID, pasteManager: pasteManager)
            }
            return
        }

        if pending.isFirstWrite && isFieldVerifiedUntouchedBaseline(for: state) {
            Self.log.info("settlePendingWrite downgrade_to_overlay reason=first_write_ignored")
            if state.context.deliveryMode == .automatic {
                pasteManager.recordLiveStreamingAXObservation(
                    .accessibilityWriteIgnored,
                    bundleID: state.context.bundleID,
                    browserURL: state.context.browserURL
                )
            }
            downgradeStateToOverlay(state: state)
            return
        }

        Self.log.info("settlePendingWrite detached reason=pending_write_unverified")
        mode = .detachedAfterInFieldWrite(DetachedState(dictationID: state.dictationID))
    }

    private func isFieldVerifiedUntouchedBaseline(for state: InFieldState) -> Bool {
        guard isTargetFocused(for: state.context),
              let afterValue = axBridge.readValue(state.context.element),
              state.spanAnchor.verifyIntact(fieldValue: afterValue, expectedStreamedText: ""),
              let currentRange = axBridge.readSelectedRange(state.context.element),
              currentRange.length == 0,
              currentRange.location == state.spanAnchor.anchorUTF16Location else {
            return false
        }
        return true
    }

    private func downgradeStateToOverlay(state: InFieldState) {
        let carriedText = state.coalescedNextPartial ?? state.latestRawPartial
        Self.log.info("downgrade_to_overlay bundle=\(state.context.bundleID ?? "nil", privacy: .public) carriedLen=\((carriedText as NSString).length, privacy: .public)")
        mode = .cursorOverlay(OverlayState(dictationID: state.dictationID, latestRawPartial: carriedText))
        overlay.begin(pinnedDisplayId: pinnedDisplayIdProvider ?? { nil })
        if !carriedText.isEmpty {
            overlay.updateText(carriedText)
        }
    }

    private func handleInFieldFailureOrDivergence(state: InFieldState, rawPartial: String) {
        if !state.didWriteAnyText {
            var nextState = state
            nextState.latestRawPartial = rawPartial
            downgradeStateToOverlay(state: nextState)
        } else {
            Self.log.info("detached_after_write bundle=\(state.context.bundleID ?? "nil", privacy: .public)")
            mode = .detachedAfterInFieldWrite(DetachedState(dictationID: state.dictationID))
        }
    }

    private func focusFailureReason(for context: PasteManager.LiveStreamingAXContext) -> String? {
        guard axBridge.frontmostPID() == context.targetProcessIdentifier else {
            return "frontmost_pid_mismatch"
        }
        var resolvedCurrentWindow: AXUIElement?
        if let expectedWindow = context.deliveryTarget.window {
            guard let currentWindow = axBridge.focusedWindow(context.targetProcessIdentifier),
                  CFEqual(expectedWindow, currentWindow) else {
                return "window_mismatch"
            }
            resolvedCurrentWindow = currentWindow
        }
        if let expectedField = context.deliveryTarget.field {
            guard let currentField = axBridge.focusedElement(context.targetProcessIdentifier),
                  CFEqual(expectedField, currentField) else {
                return "field_mismatch"
            }
        }
        if let expectedURL = context.deliveryTarget.browserURL {
            guard let currentWindow = resolvedCurrentWindow ?? axBridge.focusedWindow(context.targetProcessIdentifier),
                  let currentURL = axBridge.documentURL(currentWindow),
                  currentURL == expectedURL else {
                return "document_url_mismatch"
            }
        }
        return nil
    }

    private func isTargetFocused(for context: PasteManager.LiveStreamingAXContext) -> Bool {
        focusFailureReason(for: context) == nil
    }

    private func verifyFieldStateWithReason(for state: InFieldState) -> (value: String?, failureReason: String?) {
        if let focusReason = focusFailureReason(for: state.context) {
            return (nil, focusReason)
        }
        guard let currentValue = axBridge.readValue(state.context.element) else {
            return (nil, "read_value_nil")
        }
        guard state.spanAnchor.verifyIntact(fieldValue: currentValue, expectedStreamedText: state.verifiedStreamedText) else {
            return (nil, "span_anchor_mismatch")
        }
        guard let currentRange = axBridge.readSelectedRange(state.context.element) else {
            return (nil, "caret_nil")
        }
        guard currentRange.length == 0,
              currentRange.location == state.expectedCaretUTF16Location else {
            return (nil, "caret_mismatch")
        }
        return (currentValue, nil)
    }

    private func verifiedFieldState(for state: InFieldState) -> String? {
        verifyFieldStateWithReason(for: state).value
    }

    private func applyAXEdit(
        _ edit: LiveFieldTextDiff.Edit,
        in element: AXUIElement,
        anchorUTF16Location: Int,
        expectedCaretUTF16Location: Int,
        nextLengthUTF16: Int
    ) -> (applied: Bool, postEditCaretUTF16Location: Int, needsCaretParkAtEnd: Bool) {
        let targetRange = CFRange(
            location: anchorUTF16Location + edit.replaceUTF16Range.location,
            length: edit.replaceUTF16Range.length
        )
        if targetRange.location != expectedCaretUTF16Location || targetRange.length != 0 {
            guard axBridge.setSelectedRange(element, targetRange),
                  let actualRange = axBridge.readSelectedRange(element),
                  actualRange.location == targetRange.location,
                  actualRange.length == targetRange.length else {
                return (false, expectedCaretUTF16Location, false)
            }
        } else {
            guard let actualRange = axBridge.readSelectedRange(element),
                  actualRange.location == targetRange.location,
                  actualRange.length == targetRange.length else {
                return (false, expectedCaretUTF16Location, false)
            }
        }
        guard axBridge.setSelectedText(element, edit.replacement) else {
            return (false, expectedCaretUTF16Location, false)
        }
        let postEditCaret = targetRange.location + (edit.replacement as NSString).length
        let spanEndCaret = anchorUTF16Location + nextLengthUTF16
        return (true, postEditCaret, postEditCaret != spanEndCaret)
    }

    private func verifyAndParkCaretAfterWrite(
        element: AXUIElement,
        spanEndCaret: Int,
        postEditCaret: Int,
        needsPark: Bool
    ) -> Int? {
        guard let currentRange = axBridge.readSelectedRange(element),
              currentRange.length == 0,
              currentRange.location == postEditCaret || currentRange.location == spanEndCaret else {
            return nil
        }
        if !needsPark || currentRange.location == spanEndCaret {
            return currentRange.location
        }
        let target = CFRange(location: spanEndCaret, length: 0)
        _ = axBridge.setSelectedRange(element, target)
        guard let actual = axBridge.readSelectedRange(element),
              actual.length == 0,
              actual.location == spanEndCaret || actual.location == postEditCaret else {
            return nil
        }
        return actual.location
    }

    @discardableResult
    private func revertLiveSpanSync(
        spanText: String,
        expectedCaretUTF16Location: Int,
        alternateCaretUTF16Location: Int? = nil,
        in context: PasteManager.LiveStreamingAXContext,
        spanAnchor: LiveFieldSpanAnchor
    ) -> Bool {
        guard !spanText.isEmpty,
              isTargetFocused(for: context),
              let currentValue = axBridge.readValue(context.element),
              spanAnchor.verifyIntact(fieldValue: currentValue, expectedStreamedText: spanText),
              let currentRange = axBridge.readSelectedRange(context.element),
              currentRange.length == 0,
              currentRange.location == expectedCaretUTF16Location
                || alternateCaretUTF16Location.map({ currentRange.location == $0 }) == true else {
            return false
        }
        let spanLength = (spanText as NSString).length
        let range = CFRange(location: spanAnchor.anchorUTF16Location, length: spanLength)
        guard axBridge.setSelectedRange(context.element, range),
              let actualRange = axBridge.readSelectedRange(context.element),
              actualRange.location == range.location,
              actualRange.length == range.length else {
            return false
        }
        guard axBridge.setSelectedText(context.element, "") else {
            return false
        }
        guard let afterValue = axBridge.readValue(context.element),
              spanAnchor.verifyIntact(fieldValue: afterValue, expectedStreamedText: "") else {
            return false
        }
        guard let afterRange = axBridge.readSelectedRange(context.element),
              afterRange.length == 0,
              afterRange.location == spanAnchor.anchorUTF16Location else {
            return false
        }
        return true
    }

    private func revertLiveSpanVerified(
        spanText: String,
        expectedCaretUTF16Location: Int,
        alternateCaretUTF16Location: Int? = nil,
        usesAsync: Bool,
        in context: PasteManager.LiveStreamingAXContext,
        spanAnchor: LiveFieldSpanAnchor,
        stillOwns: @MainActor () -> Bool
    ) async -> Bool {
        guard !spanText.isEmpty,
              isTargetFocused(for: context),
              let currentValue = axBridge.readValue(context.element),
              spanAnchor.verifyIntact(fieldValue: currentValue, expectedStreamedText: spanText),
              let currentRange = axBridge.readSelectedRange(context.element),
              currentRange.length == 0,
              currentRange.location == expectedCaretUTF16Location
                || alternateCaretUTF16Location.map({ currentRange.location == $0 }) == true else {
            return false
        }
        let spanLength = (spanText as NSString).length
        let range = CFRange(location: spanAnchor.anchorUTF16Location, length: spanLength)
        guard axBridge.setSelectedRange(context.element, range),
              let actualRange = axBridge.readSelectedRange(context.element),
              actualRange.location == range.location,
              actualRange.length == range.length else {
            return false
        }
        guard axBridge.setSelectedText(context.element, "") else {
            return false
        }

        var baselineConfirmed = false
        if let afterValue = axBridge.readValue(context.element),
           spanAnchor.verifyIntact(fieldValue: afterValue, expectedStreamedText: "") {
            baselineConfirmed = true
        } else if usesAsync {
            await axBridge.sleep(asyncWriteSettleDelay)
            guard stillOwns() else { return false }
            if isTargetFocused(for: context),
               let afterValue = axBridge.readValue(context.element),
               spanAnchor.verifyIntact(fieldValue: afterValue, expectedStreamedText: "") {
                baselineConfirmed = true
            }
        }

        guard baselineConfirmed else { return false }
        guard let afterRange = axBridge.readSelectedRange(context.element),
              afterRange.length == 0,
              afterRange.location == spanAnchor.anchorUTF16Location else {
            return false
        }
        return true
    }

    private func scheduleOrRunCancelRevert(
        context: PasteManager.LiveStreamingAXContext,
        spanAnchor: LiveFieldSpanAnchor,
        verifiedSpanText: String?,
        verifiedExpectedCaret: Int,
        pendingWriteRollback: PendingWriteRollback?,
        usesAsync: Bool,
        cleanupGeneration: UInt64
    ) {
        if let pending = pendingWriteRollback {
            if isTargetFocused(for: context),
               let currentValue = axBridge.readValue(context.element),
               spanAnchor.verifyIntact(fieldValue: currentValue, expectedStreamedText: pending.text),
               revertLiveSpanSync(
                   spanText: pending.text,
                   expectedCaretUTF16Location: pending.expectedCaret,
                   alternateCaretUTF16Location: pending.spanEndCaret,
                   in: context,
                   spanAnchor: spanAnchor
               ) {
                return
            }

            let settleDelay = pending.isFirstWrite ? firstWriteProbeDelay : asyncWriteSettleDelay
            pendingCleanupTask = Task { @MainActor [weak self] in
                guard let self else { return }
                await self.axBridge.sleep(settleDelay)
                let stillOwns: @MainActor () -> Bool = { [weak self] in
                    guard let self,
                          !Task.isCancelled,
                          self.generation == cleanupGeneration,
                          case .idle = self.mode else {
                        return false
                    }
                    return true
                }
                guard stillOwns(),
                      self.isTargetFocused(for: context),
                      let currentValue = self.axBridge.readValue(context.element) else {
                    return
                }
                if spanAnchor.verifyIntact(fieldValue: currentValue, expectedStreamedText: "") {
                    return
                }
                if spanAnchor.verifyIntact(fieldValue: currentValue, expectedStreamedText: pending.text) {
                    _ = await self.revertLiveSpanVerified(
                        spanText: pending.text,
                        expectedCaretUTF16Location: pending.expectedCaret,
                        alternateCaretUTF16Location: pending.spanEndCaret,
                        usesAsync: true,
                        in: context,
                        spanAnchor: spanAnchor,
                        stillOwns: stillOwns
                    )
                } else if let span = verifiedSpanText,
                          !span.isEmpty,
                          spanAnchor.verifyIntact(fieldValue: currentValue, expectedStreamedText: span) {
                    _ = await self.revertLiveSpanVerified(
                        spanText: span,
                        expectedCaretUTF16Location: verifiedExpectedCaret,
                        usesAsync: usesAsync || pending.isFirstWrite,
                        in: context,
                        spanAnchor: spanAnchor,
                        stillOwns: stillOwns
                    )
                }
            }
            return
        }

        if let span = verifiedSpanText, !span.isEmpty {
            let reverted = revertLiveSpanSync(
                spanText: span,
                expectedCaretUTF16Location: verifiedExpectedCaret,
                in: context,
                spanAnchor: spanAnchor
            )
            if !reverted && usesAsync {
                pendingCleanupTask = Task { @MainActor [weak self] in
                    guard let self else { return }
                    await self.axBridge.sleep(self.asyncWriteSettleDelay)
                    let stillOwns: @MainActor () -> Bool = { [weak self] in
                        guard let self,
                              !Task.isCancelled,
                              self.generation == cleanupGeneration,
                              case .idle = self.mode else {
                            return false
                        }
                        return true
                    }
                    guard stillOwns(),
                          self.isTargetFocused(for: context),
                          let afterValue = self.axBridge.readValue(context.element) else {
                        return
                    }
                    if spanAnchor.verifyIntact(fieldValue: afterValue, expectedStreamedText: "") {
                        return
                    }
                    if spanAnchor.verifyIntact(fieldValue: afterValue, expectedStreamedText: span) {
                        _ = await self.revertLiveSpanVerified(
                            spanText: span,
                            expectedCaretUTF16Location: verifiedExpectedCaret,
                            usesAsync: true,
                            in: context,
                            spanAnchor: spanAnchor,
                            stillOwns: stillOwns
                        )
                    }
                }
            }
        }
    }
}
