import AppKit
import ApplicationServices
import Carbon
import CoreGraphics
import CryptoKit
import Defaults
import ObjCExceptionCatcher
import os
import UniformTypeIdentifiers

/// Pastes text into the frontmost app using CGEvent keyboard simulation.
/// Uses a transient pasteboard type to avoid polluting clipboard history managers.
final class PasteManager {

    private static let log = Logger.resonant("PasteManager")

    enum DeliveryFailure: Equatable {
        case accessibilityPermissionRequired
        case accessibilityPermissionStale
        case targetActivationFailed
        case noFrontmostTarget
        case deliveryUnverified
        case writeFailed
        case secureInputActive
        case partialDelivery
        case destinationChanged
        case unsuitableFocus

        /// Every paste will keep failing until the user changes something on
        /// their Mac, so the reason must be shown even when quiet recovery
        /// notices are preferred.
        var needsUserAction: Bool {
            switch self {
            case .secureInputActive, .accessibilityPermissionRequired, .accessibilityPermissionStale:
                return true
            default:
                return false
            }
        }
    }

    /// Privacy-preserving evidence around a delivered text region. All offsets
    /// are expressed in UTF-16, matching Accessibility ranges. Surrounding field
    /// text is hashed immediately and never retained in the receipt.
    struct UTF16InsertionAnchor: Sendable, Equatable {
        let replacedRange: SelectionRange
        let prefixUTF16Length: Int
        let suffixUTF16Length: Int
        private let prefixDigest: Data
        private let suffixDigest: Data

        init(replacedRange: SelectionRange, prefix: String, suffix: String) {
            self.replacedRange = replacedRange
            self.prefixUTF16Length = (prefix as NSString).length
            self.suffixUTF16Length = (suffix as NSString).length
            self.prefixDigest = Self.digest(prefix)
            self.suffixDigest = Self.digest(suffix)
        }

        var hasClosedBoundaries: Bool {
            prefixUTF16Length > 0 && suffixUTF16Length > 0
        }

        fileprivate func matches(prefix: String, suffix: String) -> Bool {
            Self.digest(prefix) == prefixDigest && Self.digest(suffix) == suffixDigest
        }

        private static func digest(_ value: String) -> Data {
            Data(SHA256.hash(data: Data(value.utf8)))
        }
    }

    /// Evidence captured from the target itself after a successful delivery.
    /// A receipt is intentionally unavailable for unverified keyboard targets:
    /// both the pre-delivery and post-delivery values must come from the same
    /// retained AX element before correction learning can use it.
    struct DeliveryReceipt {
        let targetProcessIdentifier: pid_t
        let targetBundleIdentifier: String?
        let targetObservedInsertedText: String
        let anchor: UTF16InsertionAnchor

        let elementIdentity: CorrectionElementIdentity?
        fileprivate let element: AXUIElement
        fileprivate let windowTitle: String?
        fileprivate let browserURL: String?

        init(
            targetProcessIdentifier: pid_t,
            targetBundleIdentifier: String?,
            targetObservedInsertedText: String,
            anchor: UTF16InsertionAnchor,
            element: AXUIElement,
            windowTitle: String?,
            browserURL: String?,
            elementIdentity: CorrectionElementIdentity? = nil
        ) {
            self.targetProcessIdentifier = targetProcessIdentifier
            self.targetBundleIdentifier = targetBundleIdentifier
            self.targetObservedInsertedText = targetObservedInsertedText
            self.anchor = anchor
            self.element = element
            self.windowTitle = windowTitle
            self.browserURL = browserURL
            self.elementIdentity = elementIdentity
        }
    }

    struct DeliveryOutcome {
        var verification: DeliveryVerification
        /// Why a dispatched delivery has no readback proof; nil when it was
        /// confirmed, failed, or never requested.
        let unconfirmedReason: DeliveryUnconfirmedReason?
        var copiedToClipboard: Bool
        /// Local correlation identifier. It is intentionally never included in
        /// analytics or remote request contracts.
        let deliveryAttemptID: UUID
        /// Source text supplied by the caller before any delivery transform.
        let requestedText: String?
        /// Plain text actually submitted to the target after smart spacing and
        /// Markdown-link stripping. Nil means no complete paste was delivered.
        let effectiveInsertedText: String?
        /// Immediate target-observed insertion, when AX evidence could isolate
        /// it without retaining surrounding field text.
        let targetObservedSettledText: String?
        /// Text-free delivery evidence usable by a later no-receipt readback.
        let deliveryAttribution: DeliveryAttribution?
        /// Compatibility signal: insertion was dispatched or clipboard-only
        /// delivery completed. Consult verification before claiming it landed.
        let delivered: Bool
        /// Return was posted when auto-send was requested. This is deliberately
        /// separate from `delivered`: a cancelled/failed send can leave text
        /// visibly pasted in the composer.
        let sent: Bool
        let partiallyDelivered: Bool
        let receipt: DeliveryReceipt?
        let targetProcessIdentifier: pid_t?
        let targetBundleIdentifier: String?

        init(
            delivered: Bool,
            sent: Bool = false,
            partiallyDelivered: Bool = false,
            receipt: DeliveryReceipt?,
            targetProcessIdentifier: pid_t? = nil,
            targetBundleIdentifier: String? = nil,
            deliveryAttemptID: UUID = UUID(),
            requestedText: String? = nil,
            effectiveInsertedText: String? = nil,
            targetObservedSettledText: String? = nil,
            deliveryAttribution: DeliveryAttribution? = nil,
            verification: DeliveryVerification? = nil,
            unconfirmedReason: DeliveryUnconfirmedReason? = nil,
            copiedToClipboard: Bool = false
        ) {
            self.verification = verification ?? DeliveryRecoveryPolicy.verification(
                delivered: delivered,
                unconfirmedReason: unconfirmedReason
            )
            self.unconfirmedReason = delivered ? unconfirmedReason : nil
            self.copiedToClipboard = copiedToClipboard
            self.deliveryAttemptID = deliveryAttemptID
            self.requestedText = requestedText
            self.effectiveInsertedText = effectiveInsertedText
            self.targetObservedSettledText = targetObservedSettledText
                ?? receipt?.targetObservedInsertedText
            self.deliveryAttribution = deliveryAttribution
            self.delivered = delivered
            self.sent = sent
            self.partiallyDelivered = partiallyDelivered
            self.receipt = receipt
            self.targetProcessIdentifier = targetProcessIdentifier
                ?? deliveryAttribution?.targetProcessIdentifier
                ?? receipt?.targetProcessIdentifier
            self.targetBundleIdentifier = targetBundleIdentifier
                ?? deliveryAttribution?.targetBundleIdentifier
                ?? receipt?.targetBundleIdentifier
        }
    }

    private static let accessibilityPreviouslyGrantedKey = "accessibilityPreviouslyGranted"

    /// What an untrusted delivery attempt should do about it.
    struct AccessibilityTrustDecision: Equatable {
        let failure: DeliveryFailure
        /// Whether to raise the system Accessibility sheet. At most once per
        /// launch — a user who dismissed it once should not get a sheet per
        /// dictation. The copied-to-clipboard fallback toast carries the
        /// remediation copy for every later attempt.
        let presentsSystemPrompt: Bool
    }

    /// Pure policy so the prompt-once rule is testable without touching AX.
    static func accessibilityTrustDecision(
        previouslyGranted: Bool,
        hasPromptedThisLaunch: Bool
    ) -> AccessibilityTrustDecision {
        AccessibilityTrustDecision(
            // A grant that used to exist and no longer does means macOS
            // invalidated it (code signature changed across an app update);
            // that needs different remediation copy than a first-time denial.
            failure: previouslyGranted ? .accessibilityPermissionStale : .accessibilityPermissionRequired,
            presentsSystemPrompt: !hasPromptedThisLaunch
        )
    }

    private enum DeliveryMethod {
        case accessibility
        case directTyping
        case pasteShortcut
    }

    struct DiagnosticSnapshot: Equatable {
        let accessibilityTrusted: Bool
        let secureInputActive: Bool
        let blockingModifierFlagsRawValue: UInt64
        let frontmostApplicationName: String?
        let frontmostBundleID: String?

        var hasBlockingModifierFlags: Bool {
            blockingModifierFlagsRawValue != 0
        }
    }

    private enum CandidateRelation {
        case focused
        case descendant(depth: Int)
        case ancestor(depth: Int)
    }

    struct TextInputSnapshot {
        let element: AXUIElement
        let value: String
        let selectedRange: CFRange?
        let targetFingerprint: ContextTargetFingerprint?
        let elementIdentity: CorrectionElementIdentity?
    }

    struct LiveStreamingAXContext {
        let element: AXUIElement
        let targetProcessIdentifier: pid_t
        let bundleID: String?
        let windowTitle: String?
        let browserURL: String?
        let deliveryMode: PasteDeliveryMode
        let deliveryTarget: DeliveryTarget
        let baselineSnapshot: TextInputSnapshot
        let anchorUTF16Location: Int
        let baselineValue: String
        let isSingleLine: Bool
        let smartSpacingContext: SmartInsertionSpacing.CursorContext
    }

    private struct TextInputCandidate {
        let element: AXUIElement
        let relation: CandidateRelation
        let role: String?
        let subrole: String?
        let value: String
        let hasReliableValue: Bool
        let placeholderValue: String?
        let selectedRange: CFRange?
        let isValueSettable: Bool

        var hasReadableValue: Bool { hasReliableValue }

        var valueMatchesPlaceholder: Bool {
            guard let placeholderValue else { return false }
            return Self.normalize(value) == Self.normalize(placeholderValue)
        }

        var insertionBaseValue: String {
            valueMatchesPlaceholder ? "" : value
        }

        var insertionSelectedRange: CFRange? {
            valueMatchesPlaceholder ? nil : selectedRange
        }

        var supportsAXValueInsertion: Bool {
            PasteManager.shouldAttemptAXValueInsertion(
                role: role,
                isValueSettable: isValueSettable,
                currentValue: insertionBaseValue,
                placeholderValue: placeholderValue
            )
        }

        var score: Int {
            relationScore + (isValueSettable ? 35 : 0)
                + (selectedRange != nil ? 20 : 0)
                + (!value.isEmpty ? 6 : 0)
                + (valueMatchesPlaceholder ? 8 : 0)
        }

        private var relationScore: Int {
            switch relation {
            case .focused:
                return 300
            case .descendant(let depth):
                return 220 - min(depth, 6) * 20
            case .ancestor(let depth):
                return 160 - min(depth, 6) * 20
            }
        }

        private static func normalize(_ value: String) -> String {
            value
                .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private struct AXInsertionAttempt {
        let baselineSnapshot: TextInputSnapshot?
        let usedAXInsertion: Bool
    }

    private struct CapturedDeliveryEvidence {
        let receipt: DeliveryReceipt?
        let attribution: DeliveryAttribution?
        let targetObservedSettledText: String?
    }

    static let shared = PasteManager()

    static let accessibilityMessagingTimeout: Float = 0.10
    static let deliveryTargetMessagingTimeout: Float = 0.025
    static let accessibilityTreeWalkBudget: Duration = .milliseconds(250)

    static let defaultMaxPasteboardSnapshotBytes = 10 * 1024 * 1024
    static let defaultMaxPasteboardSnapshotItems = 64
    static let defaultMaxPasteboardTypesPerItem = 64
    static let deferredPromisePasteboardTypes: Set<NSPasteboard.PasteboardType> = [
        NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-url"),
        NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-content-type"),
        NSPasteboard.PasteboardType("com.apple.NSFilePromiseItemMetaData"),
        NSPasteboard.PasteboardType("com.apple.pasteboard.NSFilePromiseID"),
        NSPasteboard.PasteboardType("com.apple.pasteboard.promised-file-name"),
    ]
    static let safeLightweightPasteboardTypes: Set<NSPasteboard.PasteboardType> = [
        .string,
        NSPasteboard.PasteboardType("public.utf16-plain-text"),
        NSPasteboard.PasteboardType("public.utf16-external-plain-text"),
        NSPasteboard.PasteboardType("public.plain-text"),
        .rtf,
        .html,
        .URL,
        .fileURL,
        NSPasteboard.PasteboardType("public.url-name"),
        NSPasteboard.PasteboardType("com.apple.traditional-mac-plain-text"),
        NSPasteboard.PasteboardType("com.apple.web-url"),
        NSPasteboard.PasteboardType("org.chromium.source-url"),
        // Small marker/metadata types Chromium and Electron apps (T3 Code,
        // VS Code, Slack, browsers) put next to every copy. They are not
        // declared UTTypes, so without this entry a copy made in any of
        // those apps blocked clipboard preservation and forced the slow
        // character-by-character typing fallback. The byte cap still applies.
        NSPasteboard.PasteboardType("org.chromium.internal.source-rfh-token"),
        NSPasteboard.PasteboardType("org.nspasteboard.source"),
        NSPasteboard.PasteboardType("com.apple.is-remote-clipboard"),
        NSPasteboard.PasteboardType("org.nspasteboard.TransientType"),
        NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"),
        NSPasteboard.PasteboardType("org.nspasteboard.AutoGeneratedType"),
        NSPasteboard.PasteboardType("de.petermaurer.TransientPasteboardType"),
    ]

    /// Chromium's per-site custom clipboard data can be large and slow to
    /// materialize, and it is read synchronously before the byte cap applies.
    /// Leave it out of the snapshot instead of blocking it: the restored
    /// clipboard keeps its text/HTML/URL representations and paste stays fast.
    static let snapshotOmittedPasteboardTypes: Set<NSPasteboard.PasteboardType> = [
        NSPasteboard.PasteboardType("org.chromium.web-custom-data"),
    ]

    /// Injectable transport keeps clipboard transaction tests independent of
    /// real keyboard events and the user's currently focused application.
    typealias PasteOperation = @MainActor (String, PasteDeliveryMode) async -> DeliveryOutcome
    private let pasteboard: NSPasteboard
    private let pasteOperation: PasteOperation?
    private let recoveryClipboardHoldDuration: Duration
    private let maxPasteboardSnapshotBytes: Int
    private let maxPasteboardSnapshotItems: Int
    private let maxPasteboardTypesPerItem: Int

    init(
        pasteboard: NSPasteboard = .general,
        recoveryClipboardHoldDuration: Duration = .seconds(1),
        maxPasteboardSnapshotBytes: Int = PasteManager.defaultMaxPasteboardSnapshotBytes,
        maxPasteboardSnapshotItems: Int = PasteManager.defaultMaxPasteboardSnapshotItems,
        maxPasteboardTypesPerItem: Int = PasteManager.defaultMaxPasteboardTypesPerItem,
        pasteOperation: PasteOperation? = nil
    ) {
        self.pasteboard = pasteboard
        self.recoveryClipboardHoldDuration = recoveryClipboardHoldDuration
        self.maxPasteboardSnapshotBytes = max(0, maxPasteboardSnapshotBytes)
        self.maxPasteboardSnapshotItems = max(0, maxPasteboardSnapshotItems)
        self.maxPasteboardTypesPerItem = max(0, maxPasteboardTypesPerItem)
        self.pasteOperation = pasteOperation
    }

    // Transient pasteboard type — clipboard history managers ignore entries with this type
    static let transientType = NSPasteboard.PasteboardType("de.petermaurer.TransientPasteboardType")
    private static let modifierFlagsBlockingSyntheticInput: CGEventFlags = [
        .maskCommand,
        .maskShift,
        .maskAlternate,
        .maskControl,
        .maskSecondaryFn,
    ]
    private let clipboardRestoreDelay: Duration = .milliseconds(300)
    private let targetActivationDelay: Duration = .milliseconds(250)
    private var deliveryInProgress = false
    private var deliveryClipboardChangeCount: Int?
    private var deliveryClipboardText: String?
    /// The user's clipboard as it was before this delivery first wrote to it.
    private var deliveryPreviousClipboard: PasteboardSnapshot?
    private var deliveryClipboardSnapshotAttempted = false
    private var recoveryClipboardHold: RecoveryClipboardHold?
    private var recoveryCopyChangeCount: Int?
    /// Grace after a detected ⌘V so the target reads the pasteboard before
    /// the previous clipboard comes back.
    private let recoveryClipboardPasteGrace: Duration = .milliseconds(500)
    private var activeDeliveryTarget: DeliveryTarget?
    private(set) var lastDeliveryTargetProfile: TextInputTargetProfile?
    private(set) var lastDeliveryFailure: DeliveryFailure?

    /// Set once the system Accessibility sheet has been raised in this launch.
    /// Not persisted: a relaunch is a fresh chance for the user to say yes.
    private var hasPromptedForAccessibility = false

    /// Set when the last delivery posted input successfully but no readback
    /// confirmed it, and the dispatch was trusted anyway. Names the step that
    /// was unavailable so the trust decision stays measurable.
    private(set) var lastDeliveryUnconfirmedReason: DeliveryUnconfirmedReason?

    /// Decides how a dictation into Resonant's own window is reported; see
    /// `DeliveryRecoveryPolicy.verification`.
    var isOnboardingComplete: @MainActor () -> Bool = { true }

    var lastDeliveryVerificationDowngraded: Bool {
        lastDeliveryUnconfirmedReason != nil
    }

    /// Per-target delivery behaviour observed since launch.
    private var strategyMemory = DeliveryStrategyMemory()
    /// Called each time input for the current delivery reaches the target:
    /// the moment the user sees text, before any verification wait.
    private var dispatchObserver: (@MainActor () -> Void)?
    /// The target had to be brought forward during this delivery, so its key
    /// window may not be ready for synthetic input the instant it reports
    /// frontmost.
    private var activatedTargetDuringDelivery = false
    /// This delivery set a selection range or caret over AX: a restored
    /// selection, or the caret placed by an AX value write. If keyboard
    /// delivery follows, the target may still be applying it.
    private var restoredSelectionDuringDelivery = false
    /// This delivery's AX write read back unchanged, so it went on to the
    /// keyboard path.
    private var accessibilityWriteIgnoredDuringDelivery = false
    /// What the readback after this delivery's keyboard input showed.
    private var keyboardReadbackDuringDelivery: KeyboardReadback?

    /// Readback evidence about keyboard input, the only thing the AX-write
    /// strategy is learned from. A dispatch that was merely trusted is not
    /// evidence either way.
    enum KeyboardReadback: Equatable {
        /// The text read back in the field.
        case landed
        /// A readable field read exactly as before.
        case unchanged
    }

    /// Stand-ins for the system calls on the synthetic-input path, so tests
    /// can observe what is checked, awaited and posted, and in what order.
    /// Nil in the app.
    struct SyntheticInputHooks {
        var targetIsCurrent: (NSRunningApplication?) -> Bool
        var isSecureInputActive: () -> Bool
        var blockingModifierFlags: () -> CGEventFlags
        var sleep: (Duration) async -> Void
        var postPasteShortcut: () -> Bool
        var postReturnKey: (() -> Bool)?

        init(
            targetIsCurrent: @escaping (NSRunningApplication?) -> Bool,
            isSecureInputActive: @escaping () -> Bool,
            blockingModifierFlags: @escaping () -> CGEventFlags,
            sleep: @escaping (Duration) async -> Void,
            postPasteShortcut: @escaping () -> Bool,
            postReturnKey: (() -> Bool)? = nil
        ) {
            self.targetIsCurrent = targetIsCurrent
            self.isSecureInputActive = isSecureInputActive
            self.blockingModifierFlags = blockingModifierFlags
            self.sleep = sleep
            self.postPasteShortcut = postPasteShortcut
            self.postReturnKey = postReturnKey
        }
    }
    var syntheticInputHooks: SyntheticInputHooks?

    static let syntheticDirectTypingEventUserData: Int64 = 0x5245_534F_4E41_4E54

    static func isOwnSyntheticDirectTypingEvent(
        eventType: NSEvent.EventType,
        cgEventUserData: Int64?
    ) -> Bool {
        eventType == .keyDown && cgEventUserData == syntheticDirectTypingEventUserData
    }

    static func resolvedTargetContext(
        windowTitle: String?,
        browserURL: String?,
        deliveryTarget: DeliveryTarget?
    ) -> (windowTitle: String?, browserURL: String?) {
        (
            nonEmptyTrimmed(windowTitle) ?? nonEmptyTrimmed(deliveryTarget?.windowTitle),
            nonEmptyTrimmed(browserURL) ?? nonEmptyTrimmed(deliveryTarget?.browserURL)
        )
    }

    static func resolvedTargetProfile(
        bundleID: String?,
        windowTitle: String?,
        browserURL: String?,
        bundleURL: URL? = nil,
        deliveryTarget: DeliveryTarget?
    ) -> TextInputTargetProfile {
        let context = resolvedTargetContext(
            windowTitle: windowTitle,
            browserURL: browserURL,
            deliveryTarget: deliveryTarget
        )
        return TextInputTargetProfile(
            bundleID: bundleID,
            windowTitle: context.windowTitle,
            browserURL: context.browserURL,
            bundleURL: bundleURL
        )
    }

    private static func nonEmptyTrimmed(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    /// Stand-ins for chunked direct typing (pacing and posting), so tests
    /// can observe which chunks are posted. Nil in the app.
    struct DirectTypingHooks {
        var sleep: (Duration) async -> Void
        var postChunk: (String) -> Void
        var sawUserActivity: (@MainActor () -> Bool)?

        init(
            sleep: @escaping (Duration) async -> Void,
            postChunk: @escaping (String) -> Void,
            sawUserActivity: (@MainActor () -> Bool)? = nil
        ) {
            self.sleep = sleep
            self.postChunk = postChunk
            self.sawUserActivity = sawUserActivity
        }
    }
    var directTypingHooks: DirectTypingHooks?
    /// Set when the signed-in account changes mid-delivery: nothing more is
    /// typed, sent or written to the clipboard for it.
    private var activeDeliveryAbortedForSessionChange = false
    private var activeDirectTypingTask: Task<Bool, Never>?

    /// Stops the delivery in flight because its account signed out or
    /// another signed in. Unlike Escape, this also stops typing the rest of
    /// a chunked insertion, the auto-send Return and the recovery copy.
    @MainActor
    func abortActiveDeliveryForSessionChange() {
        activeDeliveryAbortedForSessionChange = true
        activeDirectTypingTask?.cancel()
    }

    /// Stand-ins for AX attribute writes, so tests can run the AX write
    /// against a field they describe. Nil in the app.
    struct AccessibilityWriteHooks {
        var isSettable: (AXUIElement, String) -> Bool
        var set: (AXUIElement, String) -> AXError
    }
    var accessibilityWriteHooks: AccessibilityWriteHooks?

    /// Optional pasteboard string-write hook used in tests to simulate
    /// post-`clearContents()` string write failures without mutating system state.
    var pasteboardStringWriter: ((NSPasteboard, String) -> Bool)?

    /// Stand-ins for AX candidate discovery, so tests can assert messaging
    /// timeouts are applied to every traversed element before any read. Nil in the app.
    struct AccessibilityDiscoveryHooks {
        var setTimeout: (AXUIElement, Float) -> Void
        var copyElement: (AXUIElement, String) -> AXUIElement?
        var copyElementArray: (AXUIElement, String) -> [AXUIElement]
        var copyString: (AXUIElement, String) -> String?
        var copySelectedRange: (AXUIElement) -> CFRange?
        var isSettable: (AXUIElement, String) -> Bool
    }
    var accessibilityDiscoveryHooks: AccessibilityDiscoveryHooks?

    private var lastInsertion: SmartInsertionSpacing.LastDelivery?

    var hasAccessibilityPermission: Bool {
        let trusted = AXIsProcessTrusted()
        if trusted {
            UserDefaults.standard.set(true, forKey: Self.accessibilityPreviouslyGrantedKey)
        }
        return trusted
    }

    /// Reads the current value of the focused text input in the given app via AX.
    func focusedFieldContent(
        for app: NSRunningApplication?,
        windowTitle: String? = nil,
        browserURL: String? = nil
    ) -> String? {
        guard let app else { return nil }
        let axApp = makeApplicationAXElement(for: app.processIdentifier)
        guard let focused = copyElementAttribute(axApp, kAXFocusedUIElementAttribute as CFString) else {
            return nil
        }
        guard let value = copyStringAttribute(focused, kAXValueAttribute as CFString) else {
            return nil
        }

        let sanitized = AccessibilityPlaceholderFilter.sanitizeFocusedFieldValue(
            value,
            bundleID: app.bundleIdentifier,
            windowTitle: windowTitle,
            browserURL: browserURL,
            placeholderValue: copyStringAttribute(focused, kAXPlaceholderValueAttribute as CFString)
        )
        return sanitized.isEmpty ? nil : sanitized
    }

    func focusedFieldContext(for app: NSRunningApplication?) -> EmailFocusedFieldContext? {
        guard let app else { return nil }
        let axApp = makeApplicationAXElement(for: app.processIdentifier)
        guard let focused = copyElementAttribute(axApp, kAXFocusedUIElementAttribute as CFString) else {
            return nil
        }

        return EmailFocusedFieldContext(
            role: copyStringAttribute(focused, kAXRoleAttribute as CFString),
            subrole: copyStringAttribute(focused, kAXSubroleAttribute as CFString),
            title: copyStringAttribute(focused, kAXTitleAttribute as CFString),
            placeholderValue: copyStringAttribute(focused, kAXPlaceholderValueAttribute as CFString),
            identifier: copyStringAttribute(focused, kAXIdentifierAttribute as CFString),
            description: copyStringAttribute(focused, kAXDescriptionAttribute as CFString),
            help: copyStringAttribute(focused, kAXHelpAttribute as CFString)
        )
    }

    static func shouldAttemptAXValueInsertion(
        role: String?,
        isValueSettable: Bool,
        currentValue: String,
        placeholderValue: String? = nil
    ) -> Bool {
        if isValueSettable {
            return true
        }

        // Placeholder-backed web editors can report a writable-looking AX text
        // area while still relying on DOM input events to dismiss the visual
        // placeholder. AXValue mutation there leaves the placeholder drawn over
        // the inserted text, so fall back to Cmd+V.
        guard role == kAXTextAreaRole else {
            return false
        }

        if let placeholderValue,
           !normalizeAXValue(placeholderValue).isEmpty {
            return false
        }

        return normalizeAXValue(currentValue).isEmpty
    }

    static func shouldRestoreSelectionRangeForKeyboardDelivery(
        containsMarkdownLinks: Bool,
        bypassesAXValueInsertion: Bool,
        selectedRange: SelectionRange?
    ) -> Bool {
        guard let selectedRange, selectedRange.length > 0 else {
            return false
        }

        // AX-bypass targets have slow/unreliable trees — re-setting the
        // selection via tree walk stalls paste. Trust the original selection.
        return containsMarkdownLinks && !bypassesAXValueInsertion
    }

    static func shouldCaptureVerificationSnapshot(
        bypassesAXValueInsertion: Bool,
        requiresVerifiedKeyboardDelivery: Bool,
        isSelfTargeting: Bool
    ) -> Bool {
        guard !isSelfTargeting else { return false }
        return !bypassesAXValueInsertion || requiresVerifiedKeyboardDelivery
    }

    static func shouldCaptureCorrectionReceiptSnapshot(
        bypassesCorrectionReadback: Bool,
        isSelfTargeting: Bool
    ) -> Bool {
        !isSelfTargeting && !bypassesCorrectionReadback
    }

    static func shouldIssueCorrectionReceipt(
        baselineValue: String,
        postDeliveryValue: String
    ) -> Bool {
        postDeliveryValue != baselineValue
    }

    static func shouldAttemptAccessibilityDelivery(
        deliveryMode: PasteDeliveryMode,
        bypassesAXValueInsertion: Bool,
        containsMarkdownLinks: Bool
    ) -> Bool {
        switch deliveryMode {
        case .automatic:
            return !bypassesAXValueInsertion && !containsMarkdownLinks
        case .accessibility:
            return true
        case .clipboard, .directTyping:
            return false
        }
    }

    static func shouldUseDirectTyping(
        deliveryMode: PasteDeliveryMode,
        targetPrefersDirectTyping: Bool,
        containsMarkdownLinks: Bool
    ) -> Bool {
        switch deliveryMode {
        case .automatic:
            return !containsMarkdownLinks && targetPrefersDirectTyping
        case .directTyping:
            return true
        case .accessibility, .clipboard:
            return false
        }
    }

    /// Learned AX-write skipping applies only where falling back to the
    /// keyboard path is equivalent: an explicit Accessibility mode asks for
    /// the AX write, and a selection transform needs it to replace the
    /// range captured when dictation began.
    static func shouldLearnAccessibilityWriteStrategy(
        deliveryMode: PasteDeliveryMode,
        isSelectionTransform: Bool
    ) -> Bool {
        deliveryMode == .automatic && !isSelectionTransform
    }

    /// What the keyboard path that followed an ignored or skipped AX write
    /// says about the target. Skipping is learned only when the keyboard
    /// input read back as landed where the AX write had not. A readable
    /// field that stayed unchanged, or a skip that ended in a failed
    /// delivery, hands the target back to the AX write.
    static func keyboardPathObservation(
        learnsAXStrategy: Bool,
        accessibilityWriteIgnored: Bool,
        accessibilityWriteSkipped: Bool,
        keyboardReadback: KeyboardReadback?,
        delivered: Bool
    ) -> DeliveryStrategyMemory.Observation? {
        guard learnsAXStrategy, accessibilityWriteIgnored || accessibilityWriteSkipped else { return nil }
        if keyboardReadback == .unchanged || (accessibilityWriteSkipped && !delivered) {
            return .keyboardInsertionNotConfirmed
        }
        if accessibilityWriteIgnored, keyboardReadback == .landed, delivered {
            return .accessibilityWriteIgnored
        }
        return nil
    }

    /// Only keyboard input is evidence about the keyboard path, and only a
    /// definite readback: a field that changed without showing the text, or
    /// could not be read, says nothing.
    static func keyboardReadback(
        from evidence: DeliveryEvidence?,
        afterKeyboardInput: Bool
    ) -> KeyboardReadback? {
        guard afterKeyboardInput else { return nil }
        switch evidence {
        case .landed: return .landed
        case .unchanged: return .unchanged
        case .changedWithoutText, nil: return nil
        }
    }

    /// Pause before posting ⌘V. A target that was already frontmost when
    /// delivery began has been checked for focus, window and field identity
    /// and needs none. One that had to be activated may report frontmost a
    /// beat before its key window takes input, and a selection this delivery
    /// just set over AX may still be on its way to a web renderer.
    static func preDispatchSettleDelay(
        targetActivatedDuringDelivery: Bool,
        selectionRestoredDuringDelivery: Bool
    ) -> Duration {
        targetActivatedDuringDelivery || selectionRestoredDuringDelivery ? .milliseconds(50) : .zero
    }

    /// The target and Secure Input were checked on entry. Checking them
    /// again is only worth two more AX round trips when time has passed.
    static func shouldRecheckTargetBeforeDispatch(suspendedSinceLastCheck: Bool) -> Bool {
        suspendedSinceLastCheck
    }

    /// Names why a dispatch that could not be read back has no proof.
    /// Only a profile that never reads back makes a target unverifiable; a
    /// field that merely exposed no text stays unverified however often it
    /// happens, because nothing shows that any of those pastes landed.
    static func missingReadbackReason(
        readbackExpected: Bool,
        hadAdvisorySnapshot: Bool,
        isSelfTargeting: Bool
    ) -> DeliveryUnconfirmedReason {
        if isSelfTargeting { return .selfTarget }
        if hadAdvisorySnapshot { return .advisoryReadbackUnconfirmed }
        return readbackExpected ? .noReadableElement : .targetBypassesReadback
    }

    static func blockingSyntheticInputModifierFlags(from flags: CGEventFlags) -> CGEventFlags {
        flags.intersection(modifierFlagsBlockingSyntheticInput)
    }

    static func syntheticInputTargetMatches(
        expectedProcessIdentifier: pid_t?,
        frontmostProcessIdentifier: pid_t?
    ) -> Bool {
        guard let expectedProcessIdentifier else {
            return frontmostProcessIdentifier != nil
        }
        return frontmostProcessIdentifier == expectedProcessIdentifier
    }

    private static func normalizeAXValue(_ value: String) -> String {
        value
            .replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: - Live Field Streaming Helpers

    static let liveStreamingAXTimeoutSeconds: Float = 0.25

    @MainActor
    func prepareLiveStreamingAXContext(
        for targetApplication: NSRunningApplication?,
        bundleID: String?,
        windowTitle: String?,
        browserURL: String?,
        deliveryMode: PasteDeliveryMode
    ) -> LiveStreamingAXContext? {
        let requestedBundleID = bundleID ?? targetApplication?.bundleIdentifier ?? "nil"
        guard let targetApplication,
              !targetApplication.isTerminated,
              isFrontmost(targetApplication),
              AXIsProcessTrusted() else {
            debugLog("LiveFieldStreaming AX skipped: reason=untrusted_or_not_frontmost bundle=\(requestedBundleID)")
            return nil
        }
        guard deliveryMode == .automatic || deliveryMode == .accessibility else {
            debugLog("LiveFieldStreaming AX skipped: reason=delivery_mode bundle=\(requestedBundleID)")
            return nil
        }
        let isSelfTargeting = targetApplication.processIdentifier == ProcessInfo.processInfo.processIdentifier
        guard !isSelfTargeting else {
            debugLog("LiveFieldStreaming AX skipped: reason=self_target bundle=\(requestedBundleID)")
            return nil
        }

        let resolvedBundleID = bundleID ?? targetApplication.bundleIdentifier
        let targetProfile = TextInputTargetProfile(
            bundleID: resolvedBundleID,
            windowTitle: windowTitle,
            browserURL: browserURL,
            bundleURL: targetApplication.bundleURL
        )
        if deliveryMode != .accessibility {
            guard !targetProfile.bypassesAXValueInsertion else {
                debugLog("LiveFieldStreaming AX skipped: reason=profile_bypasses_ax bundle=\(resolvedBundleID ?? "nil")")
                return nil
            }
            let strategyKey = DeliveryStrategyMemory.Key(bundleID: resolvedBundleID, browserURL: browserURL)
            guard strategyMemory.allowsAccessibilityWrite(for: strategyKey) else {
                debugLog("LiveFieldStreaming AX skipped: reason=strategy_memory_blocked bundle=\(resolvedBundleID ?? "nil")")
                return nil
            }
        }

        let axApp = makeApplicationAXElement(
            for: targetApplication.processIdentifier,
            timeout: Self.liveStreamingAXTimeoutSeconds
        )
        let focusedWindow = copyElementAttribute(
            axApp,
            kAXFocusedWindowAttribute as CFString,
            timeout: Self.liveStreamingAXTimeoutSeconds
        )
        let liveWindowTitle = focusedWindow.flatMap { copyStringAttribute($0, kAXTitleAttribute as CFString) }
        let liveBrowserURL = focusedWindow.flatMap { copyStringAttribute($0, kAXDocumentAttribute as CFString) }

        guard let candidates = focusedInputCandidates(
            for: targetApplication,
            messagingTimeout: Self.liveStreamingAXTimeoutSeconds
        ) else {
            debugLog("LiveFieldStreaming AX skipped: reason=no_focused_candidates bundle=\(resolvedBundleID ?? "nil")")
            return nil
        }
        applyMessagingTimeout(Self.liveStreamingAXTimeoutSeconds, to: candidates.focusedElement)
        let resolvedLiveWindowTitle = liveWindowTitle ?? windowTitle
        let resolvedLiveBrowserURL = liveBrowserURL ?? browserURL
        let startingDeliveryTarget = DeliveryTarget(
            application: targetApplication,
            window: focusedWindow,
            field: candidates.focusedElement,
            focus: .editable,
            windowTitle: resolvedLiveWindowTitle,
            browserURL: resolvedLiveBrowserURL
        )
        for candidate in candidates.candidates {
            guard !Self.isSensitiveTextInput(role: candidate.role, subrole: candidate.subrole),
                  !candidate.valueMatchesPlaceholder,
                  let selectedRange = candidate.selectedRange,
                  selectedRange.length == 0 else {
                continue
            }
            let sanitized = AccessibilityPlaceholderFilter.sanitizeFocusedFieldValue(
                candidate.value,
                bundleID: resolvedBundleID,
                windowTitle: resolvedLiveWindowTitle,
                browserURL: resolvedLiveBrowserURL,
                placeholderValue: candidate.placeholderValue
            )
            // If placeholder sanitization stripped content, treat as placeholder and stay on overlay.
            guard sanitized == candidate.value else { continue }
            let nsValue = candidate.value as NSString
            guard selectedRange.location >= 0, selectedRange.location <= nsValue.length else {
                continue
            }
            guard isAttributeSettable(candidate.element, attribute: kAXSelectedTextRangeAttribute as CFString),
                  isAttributeSettable(candidate.element, attribute: kAXSelectedTextAttribute as CFString) else {
                continue
            }
            applyMessagingTimeout(Self.liveStreamingAXTimeoutSeconds, to: candidate.element)
            let snapshot = TextInputSnapshot(
                element: candidate.element,
                value: candidate.value,
                selectedRange: selectedRange,
                targetFingerprint: targetFingerprint(for: candidate.element, selectedRange: selectedRange),
                elementIdentity: CorrectionElementIdentity.capture(for: candidate.element)
            )
            let prefixBeforeCursor: String? = selectedRange.location > 0
                ? nsValue.substring(to: selectedRange.location)
                : nil
            let spacingTarget = SmartInsertionSpacing.Target(
                bundleID: resolvedBundleID,
                windowTitle: resolvedLiveWindowTitle,
                browserURL: resolvedLiveBrowserURL
            )
            let smartSpacingContext = SmartInsertionSpacing.cursorContext(
                textBeforeCursor: prefixBeforeCursor,
                lastDelivery: lastInsertion,
                target: spacingTarget,
                autoPunctuationEnabled: Defaults[.autoPunctuationEnabled]
            )
            let isSingleLine = candidate.role == kAXTextFieldRole
                || candidate.role == kAXComboBoxRole
                || candidate.subrole == "AXSearchField"
            return LiveStreamingAXContext(
                element: candidate.element,
                targetProcessIdentifier: targetApplication.processIdentifier,
                bundleID: resolvedBundleID,
                windowTitle: resolvedLiveWindowTitle,
                browserURL: resolvedLiveBrowserURL,
                deliveryMode: deliveryMode,
                deliveryTarget: startingDeliveryTarget,
                baselineSnapshot: snapshot,
                anchorUTF16Location: selectedRange.location,
                baselineValue: candidate.value,
                isSingleLine: isSingleLine,
                smartSpacingContext: smartSpacingContext
            )
        }
        debugLog("LiveFieldStreaming AX skipped: reason=no_writable_candidate bundle=\(resolvedBundleID ?? "nil") candidateCount=\(candidates.candidates.count)")
        return nil
    }

    @MainActor
    func recordLiveStreamingAXObservation(
        _ observation: DeliveryStrategyMemory.Observation,
        bundleID: String?,
        browserURL: String?
    ) {
        let strategyKey = DeliveryStrategyMemory.Key(bundleID: bundleID, browserURL: browserURL)
        strategyMemory.record(observation, for: strategyKey)
    }

    @MainActor
    final class LiveInFieldDeliveryTransaction {
        let deliveryAttemptID = UUID()
        let initialClipboardChangeCount: Int
        private(set) var isEnded = false
        private weak var pasteManager: PasteManager?

        fileprivate init(pasteManager: PasteManager, initialClipboardChangeCount: Int) {
            self.pasteManager = pasteManager
            self.initialClipboardChangeCount = initialClipboardChangeCount
        }

        func end() {
            guard !isEnded else { return }
            isEnded = true
            pasteManager?.endLiveInFieldDeliveryTransaction(self)
        }
    }

    @MainActor
    var isActiveDeliveryAbortedForSessionChange: Bool {
        activeDeliveryAbortedForSessionChange
    }

    @MainActor
    func captureClipboardOwnershipChangeCount() -> Int {
        if !deliveryInProgress {
            endRecoveryClipboardHold()
        }
        return pasteboard.changeCount
    }

    @MainActor
    func beginLiveInFieldDeliveryTransaction(
        deliveryTarget: DeliveryTarget,
        clipboardText: String?,
        expectedClipboardChangeCount: Int? = nil
    ) -> LiveInFieldDeliveryTransaction? {
        guard !deliveryInProgress else { return nil }
        deliveryInProgress = true
        activeDeliveryAbortedForSessionChange = false
        endRecoveryClipboardHold()
        let changeCount = expectedClipboardChangeCount ?? pasteboard.changeCount
        deliveryClipboardChangeCount = changeCount
        deliveryClipboardText = clipboardText
        deliveryPreviousClipboard = nil
        activeDeliveryTarget = deliveryTarget
        lastDeliveryFailure = nil
        lastDeliveryUnconfirmedReason = nil
        return LiveInFieldDeliveryTransaction(
            pasteManager: self,
            initialClipboardChangeCount: changeCount
        )
    }

    @MainActor
    private func endLiveInFieldDeliveryTransaction(_ transaction: LiveInFieldDeliveryTransaction) {
        deliveryInProgress = false
        activeDeliveryAbortedForSessionChange = false
        activeDirectTypingTask = nil
        dispatchObserver = nil
        activeDeliveryTarget = nil
        deliveryClipboardChangeCount = nil
        deliveryClipboardText = nil
        deliveryPreviousClipboard = nil
    }

    @MainActor
    func finalizeLiveInFieldDelivery(
        transaction: LiveInFieldDeliveryTransaction,
        deliveryTarget: DeliveryTarget,
        baselineSnapshot: TextInputSnapshot,
        requestedText: String,
        effectivePlainText: String,
        smartSpacedText: String,
        targetApplication: NSRunningApplication?,
        bundleID: String?,
        windowTitle: String?,
        browserURL: String?,
        copyToClipboard: Bool,
        autoSend: Bool,
        captureReceipt: Bool,
        targetGuard: (@MainActor () -> Bool)? = nil,
        ownershipGuard: (@MainActor () -> Bool)? = nil,
        onDispatch: (@MainActor () -> Void)? = nil
    ) async -> DeliveryOutcome {
        func isStillOwned() -> Bool {
            !Task.isCancelled && !activeDeliveryAbortedForSessionChange && (ownershipGuard?() ?? true)
        }

        let deliveryAttemptID = transaction.deliveryAttemptID
        activeDeliveryTarget = deliveryTarget
        deliveryClipboardText = smartSpacedText

        onDispatch?()

        let resolvedBundleID = bundleID ?? targetApplication?.bundleIdentifier
        let deliveryEvidence = captureDeliveryEvidence(
            baselineSnapshot: baselineSnapshot,
            targetApplication: targetApplication,
            bundleID: resolvedBundleID,
            windowTitle: windowTitle,
            browserURL: browserURL,
            retainReceipt: captureReceipt && !autoSend
        )

        lastInsertion = SmartInsertionSpacing.LastDelivery(
            deliveredText: effectivePlainText,
            target: SmartInsertionSpacing.Target(
                bundleID: resolvedBundleID,
                windowTitle: windowTitle,
                browserURL: browserURL
            )
        )

        var copied = false
        if copyToClipboard, isStillOwned() {
            copied = copyRecoveryIfStillOwned(
                text: smartSpacedText,
                expectedChangeCount: deliveryClipboardChangeCount,
                pasteboard: pasteboard
            )
        }

        var sent = false
        if autoSend, isStillOwned() {
            let targetProfile = TextInputTargetProfile(
                bundleID: resolvedBundleID,
                windowTitle: windowTitle,
                browserURL: browserURL,
                bundleURL: targetApplication?.bundleURL
            )
            await syntheticInputSleep(sendDelay(for: targetProfile))
            if isStillOwned() {
                if targetGuard?() == false {
                    lastDeliveryFailure = .destinationChanged
                } else {
                    sent = await sendReturn(
                        expectedTargetApplication: targetApplication,
                        targetGuard: targetGuard,
                        ownershipGuard: ownershipGuard
                    )
                }
            }
            if !sent, !copyToClipboard, isStillOwned() {
                if let previousClipboard = snapshotPasteboard(pasteboard) {
                    copied = copyRecoveryIfStillOwned(
                        text: smartSpacedText,
                        expectedChangeCount: deliveryClipboardChangeCount,
                        pasteboard: pasteboard,
                        fallbackSnapshot: previousClipboard
                    )
                    if copied {
                        recoveryCopyChangeCount = pasteboard.changeCount
                        beginRecoveryClipboardHold(previous: previousClipboard, duration: recoveryClipboardHoldDuration)
                    }
                }
            }
        }

        return DeliveryOutcome(
            delivered: true,
            sent: sent,
            partiallyDelivered: false,
            receipt: deliveryEvidence?.receipt,
            targetProcessIdentifier: targetApplication?.processIdentifier,
            targetBundleIdentifier: resolvedBundleID,
            deliveryAttemptID: deliveryAttemptID,
            requestedText: requestedText,
            effectiveInsertedText: effectivePlainText,
            targetObservedSettledText: deliveryEvidence?.targetObservedSettledText,
            deliveryAttribution: deliveryEvidence?.attribution,
            verification: DeliveryRecoveryPolicy.verification(
                delivered: true,
                unconfirmedReason: nil,
                onboardingCompleted: isOnboardingComplete()
            ),
            unconfirmedReason: nil,
            copiedToClipboard: copied
        )
    }

    @MainActor
    func makePartialLiveStreamRecoveryOutcome(
        requestedText: String,
        recoveryText: String,
        targetApplication: NSRunningApplication?,
        bundleID: String?,
        copyToClipboard: Bool,
        transaction: LiveInFieldDeliveryTransaction? = nil,
        deliveryTarget: DeliveryTarget? = nil,
        expectedClipboardChangeCount: Int? = nil
    ) -> DeliveryOutcome {
        let ownedTransaction: LiveInFieldDeliveryTransaction?
        if transaction == nil {
            ownedTransaction = beginLiveInFieldDeliveryTransaction(
                deliveryTarget: deliveryTarget ?? DeliveryTarget(
                    application: targetApplication,
                    window: nil,
                    field: nil,
                    focus: .unknown,
                    windowTitle: nil,
                    browserURL: nil
                ),
                clipboardText: recoveryText,
                expectedClipboardChangeCount: expectedClipboardChangeCount
            )
        } else {
            ownedTransaction = nil
        }
        defer { ownedTransaction?.end() }

        guard let activeTransaction = transaction ?? ownedTransaction else {
            return DeliveryOutcome(
                delivered: false,
                sent: false,
                partiallyDelivered: true,
                receipt: nil,
                targetProcessIdentifier: targetApplication?.processIdentifier,
                targetBundleIdentifier: bundleID ?? targetApplication?.bundleIdentifier,
                deliveryAttemptID: UUID(),
                requestedText: requestedText,
                effectiveInsertedText: nil,
                verification: .failed,
                copiedToClipboard: false
            )
        }

        lastDeliveryFailure = .partialDelivery
        var copied = false
        if !Task.isCancelled && !activeDeliveryAbortedForSessionChange {
            if copyToClipboard {
                copied = copyRecoveryIfStillOwned(
                    text: recoveryText,
                    expectedChangeCount: deliveryClipboardChangeCount,
                    pasteboard: pasteboard
                )
                if copied {
                    recoveryCopyChangeCount = pasteboard.changeCount
                }
            } else if let previousClipboard = snapshotPasteboard(pasteboard) {
                copied = copyRecoveryIfStillOwned(
                    text: recoveryText,
                    expectedChangeCount: deliveryClipboardChangeCount,
                    pasteboard: pasteboard,
                    fallbackSnapshot: previousClipboard
                )
                if copied {
                    recoveryCopyChangeCount = pasteboard.changeCount
                    beginRecoveryClipboardHold(previous: previousClipboard, duration: nil)
                }
            }
        }
        return DeliveryOutcome(
            delivered: false,
            sent: false,
            partiallyDelivered: true,
            receipt: nil,
            targetProcessIdentifier: targetApplication?.processIdentifier,
            targetBundleIdentifier: bundleID ?? targetApplication?.bundleIdentifier,
            deliveryAttemptID: activeTransaction.deliveryAttemptID,
            requestedText: requestedText,
            effectiveInsertedText: nil,
            verification: .failed,
            copiedToClipboard: copied
        )
    }

    // MARK: - Paste

    @MainActor
    func paste(text: String) async -> Bool {
        let outcome = await deliverWithOutcome(
            text: text,
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryMode: .automatic
        )
        return outcome.delivered
    }

    @MainActor
    func deliver(
        text: String,
        copyToClipboard: Bool,
        autoPaste: Bool,
        autoSend: Bool,
        targetApplication: NSRunningApplication?,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        selectedRange: SelectionRange? = nil,
        deliveryMode: PasteDeliveryMode = .automatic,
        isSelectionTransform: Bool = false
    ) async -> Bool {
        let outcome = await deliverWithOutcome(
            text: text,
            copyToClipboard: copyToClipboard,
            autoPaste: autoPaste,
            autoSend: autoSend,
            captureReceipt: false,
            targetApplication: targetApplication,
            windowTitle: windowTitle,
            browserURL: browserURL,
            selectedRange: selectedRange,
            deliveryMode: deliveryMode,
            isSelectionTransform: isSelectionTransform
        )
        return outcome.delivered
    }

    /// Delivers text while returning target-observed evidence suitable for
    /// correction learning. Existing callers can continue using `deliver`,
    /// which remains a Bool-returning compatibility wrapper.
    @MainActor
    func deliverWithOutcome(
        text: String,
        copyToClipboard: Bool,
        autoPaste: Bool,
        autoSend: Bool,
        captureReceipt: Bool = true,
        targetApplication: NSRunningApplication?,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        selectedRange: SelectionRange? = nil,
        expectedSelectedText: String? = nil,
        deliveryMode: PasteDeliveryMode = .automatic,
        deliveryTarget: DeliveryTarget? = nil,
        isSelectionTransform: Bool = false,
        onDispatch: (@MainActor () -> Void)? = nil
    ) async -> DeliveryOutcome {
        let deliveryAttemptID = UUID()
        guard !Task.isCancelled else {
            return DeliveryOutcome(
                delivered: false,
                receipt: nil,
                deliveryAttemptID: deliveryAttemptID,
                requestedText: text
            )
        }
        guard !text.isEmpty else {
            return DeliveryOutcome(
                delivered: true,
                receipt: nil,
                deliveryAttemptID: deliveryAttemptID,
                requestedText: text,
                effectiveInsertedText: autoPaste ? text : nil,
                verification: .notRequested
            )
        }
        guard autoPaste || copyToClipboard else {
            return DeliveryOutcome(
                delivered: true,
                receipt: nil,
                deliveryAttemptID: deliveryAttemptID,
                requestedText: text,
                verification: .notRequested
            )
        }

        if autoPaste {
            // One clipboard transaction owns delivery at a time. A recovery
            // shortcut must not interleave with an in-flight dictation.
            guard !deliveryInProgress else {
                return DeliveryOutcome(delivered: false, receipt: nil, requestedText: text)
            }
            deliveryInProgress = true
            activeDeliveryAbortedForSessionChange = false
            // A newer dictation supersedes an earlier recovery copy. Put the
            // user's clipboard back first so this delivery snapshots it, not
            // the stale dictation.
            endRecoveryClipboardHold()
            deliveryClipboardChangeCount = self.pasteboard.changeCount
            deliveryClipboardText = nil
            deliveryPreviousClipboard = nil
            deliveryClipboardSnapshotAttempted = false
            activeDeliveryTarget = deliveryTarget ?? captureDeliveryTarget()
            let resolvedContext = Self.resolvedTargetContext(
                windowTitle: windowTitle,
                browserURL: browserURL,
                deliveryTarget: activeDeliveryTarget
            )
            let initialTargetApp = activeDeliveryTarget?.application ?? resolveTargetApplication(preferred: targetApplication)
            lastDeliveryTargetProfile = Self.resolvedTargetProfile(
                bundleID: initialTargetApp?.bundleIdentifier,
                windowTitle: resolvedContext.windowTitle,
                browserURL: resolvedContext.browserURL,
                bundleURL: initialTargetApp?.bundleURL,
                deliveryTarget: activeDeliveryTarget
            )
            dispatchObserver = onDispatch
            defer {
                deliveryInProgress = false
                activeDeliveryAbortedForSessionChange = false
                activeDirectTypingTask = nil
                dispatchObserver = nil
                activeDeliveryTarget = nil
                deliveryClipboardChangeCount = nil
                deliveryClipboardText = nil
                deliveryPreviousClipboard = nil
                deliveryClipboardSnapshotAttempted = false
            }
            var outcome: DeliveryOutcome
            if let pasteOperation {
                outcome = await pasteOperation(text, deliveryMode)
            } else {
                outcome = await pasteWithOutcome(
                    text: text,
                    deliveryAttemptID: deliveryAttemptID,
                    restoreClipboard: !copyToClipboard,
                    autoSend: autoSend,
                    captureReceipt: captureReceipt && !autoSend,
                    targetApplication: targetApplication,
                    windowTitle: resolvedContext.windowTitle,
                    browserURL: resolvedContext.browserURL,
                    selectedRange: selectedRange,
                    expectedSelectedText: expectedSelectedText,
                    deliveryMode: deliveryMode,
                    isSelectionTransform: isSelectionTransform
                )
            }
            if DeliveryRecoveryPolicy.shouldKeepClipboard(copyRequested: copyToClipboard, verification: outcome.verification)
                || (autoSend && outcome.delivered && !outcome.sent),
               !activeDeliveryAbortedForSessionChange,
               !Task.isCancelled || outcome.delivered || outcome.partiallyDelivered {
                // A copy the user didn't ask for only borrows the clipboard;
                // the previous contents come back once the hold ends. When copy
                // wasn't requested, only borrow the clipboard if we hold a valid
                // restorable snapshot of what was previously on it.
                if copyToClipboard {
                    outcome.copiedToClipboard = copyRecoveryIfStillOwned(
                        text: deliveryClipboardText ?? text,
                        expectedChangeCount: deliveryClipboardChangeCount,
                        pasteboard: pasteboard
                    )
                    if outcome.copiedToClipboard {
                        recoveryCopyChangeCount = pasteboard.changeCount
                    }
                } else {
                    let previousClipboard: PasteboardSnapshot? = deliveryClipboardSnapshotAttempted
                        ? deliveryPreviousClipboard
                        : snapshotPasteboard(pasteboard)
                    if let previousClipboard {
                        outcome.copiedToClipboard = copyRecoveryIfStillOwned(
                            text: deliveryClipboardText ?? text,
                            expectedChangeCount: deliveryClipboardChangeCount,
                            pasteboard: pasteboard,
                            fallbackSnapshot: previousClipboard
                        )
                        if outcome.copiedToClipboard {
                            recoveryCopyChangeCount = pasteboard.changeCount
                            // Nothing reached the target, so a manual ⌘V is the
                            // only way the words land. Keep the copy until the
                            // user copies something or dictates again instead of
                            // reverting before they can react.
                            beginRecoveryClipboardHold(
                                previous: previousClipboard,
                                duration: outcome.verification == .failed ? nil : recoveryClipboardHoldDuration
                            )
                        }
                    }
                }
            }
            return outcome
        }

        let copied = copy(text: text)
        return DeliveryOutcome(
            delivered: copied,
            receipt: nil,
            deliveryAttemptID: deliveryAttemptID,
            requestedText: text,
            verification: copied ? .notRequested : .failed,
            copiedToClipboard: copied
        )
    }

    @MainActor
    func selectionPostEditAction(
        originalText: String,
        replacedText: String,
        targetApplication: NSRunningApplication?,
        windowTitle: String?,
        browserURL: String?,
        deliveryMode: PasteDeliveryMode,
        deliveryTarget: DeliveryTarget?
    ) -> SelectionReplacementSafety.PostEditAction {
        guard let resolvedTarget = deliveryTarget?.application ?? targetApplication ?? frontmostApplication() else {
            return .copyOriginal
        }
        let targetContext = Self.resolvedTargetContext(
            windowTitle: windowTitle,
            browserURL: browserURL,
            deliveryTarget: deliveryTarget
        )
        let targetProfile = TextInputTargetProfile(
            bundleID: resolvedTarget.bundleIdentifier,
            windowTitle: targetContext.windowTitle,
            browserURL: targetContext.browserURL,
            bundleURL: resolvedTarget.bundleURL
        )
        let isSelfTargeting = resolvedTarget.processIdentifier == ProcessInfo.processInfo.processIdentifier
        let bypassesAX = deliveryMode == .accessibility
            ? false
            : targetProfile.bypassesAXValueInsertion || isSelfTargeting
        if SelectionReplacementSafety.allowsUnverifiedKeyboardUndo(
            targetKind: targetProfile.kind,
            bypassesAXValueInsertion: bypassesAX
        ) {
            return .undo
        }
        let currentField = currentMatchingFocusedField(
            for: resolvedTarget,
            capturedField: deliveryTarget?.field
        )
        let liveSelection = currentField.flatMap {
            liveSelectedText(from: $0, allowRangeFallback: false)
        }
        return SelectionReplacementSafety.postEditAction(
            targetKind: targetProfile.kind,
            bypassesAXValueInsertion: bypassesAX,
            liveFocusedFieldMatchesTarget: currentField != nil,
            liveSelectedText: liveSelection,
            originalText: originalText,
            replacedText: replacedText
        )
    }

    private func currentMatchingFocusedField(
        for application: NSRunningApplication?,
        capturedField: AXUIElement?
    ) -> AXUIElement? {
        guard let app = application,
              isFrontmost(app),
              let capturedField else {
            return nil
        }
        let axApp = makeApplicationAXElement(
            for: app.processIdentifier,
            timeout: Self.deliveryTargetMessagingTimeout
        )
        let currentField = copyElementAttribute(
            axApp,
            kAXFocusedUIElementAttribute as CFString,
            timeout: Self.deliveryTargetMessagingTimeout
        )
        let fieldsEqual = currentField.map { CFEqual(capturedField, $0) } ?? false
        guard SelectionReplacementSafety.focusedFieldStillMatchesCapturedTarget(
            hasCurrentField: currentField != nil,
            hasCapturedField: true,
            fieldsEqual: fieldsEqual
        ) else {
            return nil
        }
        return currentField
    }

    /// Restores the original selected text after a selection transform when
    /// the user clicks Undo on the non-activating cursor confirmation pill.
    @MainActor
    func undoSelectionReplacement(
        originalText: String,
        replacedText: String,
        originalRange: SelectionRange?,
        targetApplication: NSRunningApplication?,
        windowTitle: String?,
        browserURL: String?,
        deliveryMode: PasteDeliveryMode,
        deliveryTarget: DeliveryTarget?
    ) async -> Bool {
        let resolvedTarget = deliveryTarget?.application ?? targetApplication ?? frontmostApplication()
        guard let resolvedTarget, isFrontmost(resolvedTarget) else {
            return false
        }
        if let deliveryTarget, !captureDeliveryTarget().matches(deliveryTarget) {
            return false
        }

        // Strategy A: deterministic AX exact-match replacement bound to the exact
        // verified target candidate when any AX text value is readable.
        let focusedCandidates = focusedInputCandidates(for: resolvedTarget)
        let candidates = focusedCandidates?.candidates ?? []
        let hasReadableAXValue = candidates.contains { $0.hasReadableValue }
        let replacedLength = (replacedText as NSString).length
        let targetContext = Self.resolvedTargetContext(
            windowTitle: windowTitle,
            browserURL: browserURL,
            deliveryTarget: deliveryTarget
        )
        let targetProfile = TextInputTargetProfile(
            bundleID: resolvedTarget.bundleIdentifier,
            windowTitle: targetContext.windowTitle,
            browserURL: targetContext.browserURL,
            bundleURL: resolvedTarget.bundleURL
        )
        let isSelfTargeting = resolvedTarget.processIdentifier == ProcessInfo.processInfo.processIdentifier
        let bypassesAX = deliveryMode == .accessibility
            ? false
            : targetProfile.bypassesAXValueInsertion || isSelfTargeting
        let allowsAXRangeMutation = SelectionReplacementSafety.allowsAXRangeMutationForSelectionAction(
            targetKind: targetProfile.kind,
            bypassesAXValueInsertion: bypassesAX
        )

        if hasReadableAXValue && allowsAXRangeMutation {
            guard let originalRange,
                  originalRange.location >= 0,
                  replacedLength > 0,
                  let candidate = verifiedTargetCandidate(from: focusedCandidates, deliveryTarget: deliveryTarget),
                  candidateSliceMatches(
                      candidate,
                      expectedText: replacedText,
                      in: SelectionRange(location: originalRange.location, length: replacedLength)
                  ) else {
                // Readable field value changed (or cleared to "") or element is unbound.
                // Never fire Cmd+Z into an unrelated edit.
                return false
            }

            let replacedCFRange = CFRange(location: originalRange.location, length: replacedLength)
            let focusedElement = focusedCandidates?.focusedElement ?? candidate.element
            let allowsAX = Self.shouldAttemptAccessibilityDelivery(
                deliveryMode: deliveryMode,
                bypassesAXValueInsertion: bypassesAX,
                containsMarkdownLinks: Self.containsMarkdownLinks(originalText)
            )

            if allowsAX,
               candidate.supportsAXValueInsertion,
               tryInsertText(
                   originalText,
                   into: candidate,
                   focusedElement: focusedElement,
                   restoreSelectedRange: replacedCFRange
               ) {
                var restoredRange = CFRange(
                    location: originalRange.location,
                    length: (originalText as NSString).length
                )
                if let rangeValue = AXValueCreate(.cfRange, &restoredRange) {
                    _ = setSelectedTextRange(rangeValue, in: candidate.element)
                }
                return true
            }

            let targetRange = SelectionRange(location: originalRange.location, length: replacedLength)
            guard prepareSelectionForKeyboardReplacement(
                on: candidate.element,
                expectedText: replacedText,
                range: targetRange
            ) else {
                return false
            }

            let fallbackMode: PasteDeliveryMode = deliveryMode == .directTyping ? .directTyping : .clipboard
            let outcome = await deliverWithOutcome(
                text: originalText,
                copyToClipboard: false,
                autoPaste: true,
                autoSend: false,
                captureReceipt: false,
                targetApplication: resolvedTarget,
                windowTitle: targetContext.windowTitle,
                browserURL: targetContext.browserURL,
                selectedRange: targetRange,
                deliveryMode: fallbackMode,
                deliveryTarget: deliveryTarget,
                isSelectionTransform: true
            )
            if outcome.delivered {
                var restoredRange = CFRange(
                    location: originalRange.location,
                    length: (originalText as NSString).length
                )
                if let rangeValue = AXValueCreate(.cfRange, &restoredRange) {
                    _ = setSelectedTextRange(rangeValue, in: candidate.element)
                }
                return true
            }
            return false
        }

        // Strategy B: universal Cmd+Z fallback ONLY when no AX field value is readable
        // (e.g. Electron/Chrome) and the live selection on the target field matches or is empty.
        let allowRangeFallback = SelectionReplacementSafety.allowsRangeSliceFallbackForLiveSelection(
            targetKind: targetProfile.kind,
            bypassesAXValueInsertion: bypassesAX
        )
        let allowsUnverifiedUndo = SelectionReplacementSafety.allowsUnverifiedKeyboardUndo(
            targetKind: targetProfile.kind,
            bypassesAXValueInsertion: bypassesAX
        )
        if !allowsUnverifiedUndo {
            guard originalText != replacedText,
                  let liveElement = currentMatchingFocusedField(
                      for: resolvedTarget,
                      capturedField: deliveryTarget?.field
                  ),
                  liveSelectedText(from: liveElement, allowRangeFallback: false) == replacedText else {
                return false
            }
        } else if let liveElement = deliveryTarget?.field ?? focusedCandidates?.focusedElement,
                  let currentSelection = liveSelectedText(from: liveElement, allowRangeFallback: allowRangeFallback),
                  currentSelection != replacedText {
            return false
        }
        guard ensureAccessibilityForInput(),
              syntheticInputTargetIsCurrent(resolvedTarget),
              !isSecureInputActive() else {
            return false
        }
        return postUndoShortcutEvents()
    }

    @MainActor
    private func clipboardFallbackOutcome(for text: String) -> DeliveryOutcome {
        lastDeliveryFailure = .destinationChanged
        let copied = copy(text: text)
        return DeliveryOutcome(
            delivered: false,
            receipt: nil,
            deliveryAttemptID: UUID(),
            requestedText: text,
            verification: .failed,
            copiedToClipboard: copied
        )
    }

    private func verifiedTargetCandidate(
        from focusedCandidates: FocusedInputCandidates?,
        deliveryTarget: DeliveryTarget?
    ) -> TextInputCandidate? {
        let candidates = focusedCandidates?.candidates ?? []
        if let field = deliveryTarget?.field {
            return candidates.first(where: { CFEqual($0.element, field) })
        }
        if let focused = focusedCandidates?.focusedElement {
            return candidates.first(where: { CFEqual($0.element, focused) })
        }
        return nil
    }

    private func candidateSliceMatches(
        _ candidate: TextInputCandidate,
        expectedText: String,
        in range: SelectionRange
    ) -> Bool {
        guard candidate.hasReadableValue,
              range.location >= 0,
              range.length > 0 else {
            return false
        }
        let expectedNSLength = (expectedText as NSString).length
        guard range.length == expectedNSLength else {
            return false
        }
        let fieldValue = candidate.value as NSString
        guard fieldValue.length >= range.location + range.length else {
            return false
        }
        let slice = fieldValue.substring(
            with: NSRange(location: range.location, length: range.length)
        )
        return slice == expectedText
    }

    private func prepareSelectionForKeyboardReplacement(
        on element: AXUIElement,
        expectedText: String,
        range: SelectionRange
    ) -> Bool {
        if let liveRange = copySelectedRangeAttribute(element),
           liveRange.location == range.location,
           liveRange.length == range.length,
           liveSelectedText(from: element) == expectedText {
            return true
        }
        var targetCFRange = CFRange(location: range.location, length: range.length)
        guard let rangeValue = AXValueCreate(.cfRange, &targetCFRange) else {
            return false
        }
        guard setSelectedTextRange(rangeValue, in: element) else {
            return false
        }
        guard let restoredRange = copySelectedRangeAttribute(element),
              restoredRange.location == range.location,
              restoredRange.length == range.length else {
            return false
        }
        return liveSelectedText(from: element) == expectedText
    }

    private func liveSelectedText(for targetApplication: NSRunningApplication) -> String? {
        let axApp = AXUIElementCreateApplication(targetApplication.processIdentifier)
        guard let focused = copyElementAttribute(axApp, kAXFocusedUIElementAttribute as CFString) else {
            return nil
        }
        return liveSelectedText(from: focused)
    }

    private func liveSelectedText(from element: AXUIElement, allowRangeFallback: Bool = true) -> String? {
        if let direct = copyStringAttribute(element, kAXSelectedTextAttribute as CFString),
           !direct.isEmpty {
            return direct
        }
        if let markerRange = copySelectedTextMarkerRange(from: element) {
            var markerTextRef: AnyObject?
            if AXUIElementCopyParameterizedAttributeValue(
                element,
                "AXStringForTextMarkerRange" as CFString,
                markerRange,
                &markerTextRef
            ) == .success,
               let markerText = markerTextRef as? String,
               !markerText.isEmpty {
                return markerText
            }
        }
        if allowRangeFallback,
           let selRange = copySelectedRangeAttribute(element),
           selRange.location >= 0,
           selRange.length > 0,
           let value = copyStringAttribute(element, kAXValueAttribute as CFString),
           !value.isEmpty {
            let placeholder = copyStringAttribute(element, kAXPlaceholderValueAttribute as CFString)
            if placeholder != value {
                let nsValue = value as NSString
                if selRange.location + selRange.length <= nsValue.length {
                    let sliced = nsValue.substring(
                        with: NSRange(location: selRange.location, length: selRange.length)
                    )
                    if !sliced.isEmpty {
                        return sliced
                    }
                }
            }
        }
        return nil
    }

    /// Delivers text from an interactive selection-transform follow-up action
    /// ("Apply as edit" / "Paste words") only after binding verification to the
    /// exact target element and confirming its selection still matches
    /// `expectedSelectedText`; otherwise falls back safely to the clipboard.
    @MainActor
    func deliverSelectionFollowUp(
        text: String,
        expectedSelectedText: String,
        copyToClipboard: Bool,
        targetApplication: NSRunningApplication?,
        windowTitle: String?,
        browserURL: String?,
        selectedRange: SelectionRange?,
        deliveryMode: PasteDeliveryMode,
        deliveryTarget: DeliveryTarget?,
        isSelectionTransform: Bool,
        onDispatch: (@MainActor () -> Void)? = nil
    ) async -> DeliveryOutcome {
        let resolvedTarget = deliveryTarget?.application ?? targetApplication ?? frontmostApplication()
        guard let resolvedTarget, isFrontmost(resolvedTarget) else {
            return clipboardFallbackOutcome(for: text)
        }
        if let deliveryTarget, !captureDeliveryTarget().matches(deliveryTarget) {
            return clipboardFallbackOutcome(for: text)
        }

        let focusedCandidates = focusedInputCandidates(for: resolvedTarget)
        let candidates = focusedCandidates?.candidates ?? []
        let hasReadableAXValue = candidates.contains { $0.hasReadableValue }
        let targetContext = Self.resolvedTargetContext(
            windowTitle: windowTitle,
            browserURL: browserURL,
            deliveryTarget: deliveryTarget
        )
        let targetProfile = TextInputTargetProfile(
            bundleID: resolvedTarget.bundleIdentifier,
            windowTitle: targetContext.windowTitle,
            browserURL: targetContext.browserURL,
            bundleURL: resolvedTarget.bundleURL
        )
        let isSelfTargeting = resolvedTarget.processIdentifier == ProcessInfo.processInfo.processIdentifier
        let bypassesAX = deliveryMode == .accessibility
            ? false
            : targetProfile.bypassesAXValueInsertion || isSelfTargeting
        let allowsAXRangeMutation = SelectionReplacementSafety.allowsAXRangeMutationForSelectionAction(
            targetKind: targetProfile.kind,
            bypassesAXValueInsertion: bypassesAX
        )

        if hasReadableAXValue && allowsAXRangeMutation {
            guard let selectedRange,
                  selectedRange.location >= 0,
                  selectedRange.length > 0,
                  let candidate = verifiedTargetCandidate(from: focusedCandidates, deliveryTarget: deliveryTarget),
                  candidateSliceMatches(
                      candidate,
                      expectedText: expectedSelectedText,
                      in: selectedRange
                  ) else {
                return clipboardFallbackOutcome(for: text)
            }

            let targetCFRange = CFRange(location: selectedRange.location, length: selectedRange.length)
            let focusedElement = focusedCandidates?.focusedElement ?? candidate.element
            let allowsAX = Self.shouldAttemptAccessibilityDelivery(
                deliveryMode: deliveryMode,
                bypassesAXValueInsertion: bypassesAX,
                containsMarkdownLinks: Self.containsMarkdownLinks(text)
            )

            if allowsAX,
               candidate.supportsAXValueInsertion,
               tryInsertText(
                   text,
                   into: candidate,
                   focusedElement: focusedElement,
                   restoreSelectedRange: targetCFRange
               ) {
                onDispatch?()
                let copied = copyToClipboard ? copy(text: text) : false
                return DeliveryOutcome(
                    delivered: true,
                    receipt: nil,
                    targetProcessIdentifier: resolvedTarget.processIdentifier,
                    targetBundleIdentifier: resolvedTarget.bundleIdentifier,
                    deliveryAttemptID: UUID(),
                    requestedText: text,
                    effectiveInsertedText: text,
                    verification: .verified,
                    copiedToClipboard: copied
                )
            }

            guard prepareSelectionForKeyboardReplacement(
                on: candidate.element,
                expectedText: expectedSelectedText,
                range: selectedRange
            ) else {
                return clipboardFallbackOutcome(for: text)
            }

            let fallbackMode: PasteDeliveryMode = deliveryMode == .directTyping ? .directTyping : .clipboard
            return await deliverWithOutcome(
                text: text,
                copyToClipboard: copyToClipboard,
                autoPaste: true,
                autoSend: false,
                captureReceipt: false,
                targetApplication: resolvedTarget,
                windowTitle: targetContext.windowTitle,
                browserURL: targetContext.browserURL,
                selectedRange: selectedRange,
                deliveryMode: fallbackMode,
                deliveryTarget: deliveryTarget,
                isSelectionTransform: isSelectionTransform || !expectedSelectedText.isEmpty,
                onDispatch: onDispatch
            )
        }

        let liveElement: AXUIElement?
        if let field = deliveryTarget?.field {
            guard let focused = focusedCandidates?.focusedElement,
                  CFEqual(focused, field) else {
                return clipboardFallbackOutcome(for: text)
            }
            liveElement = field
        } else {
            liveElement = focusedCandidates?.focusedElement
        }
        let allowRangeFallback = SelectionReplacementSafety.allowsRangeSliceFallbackForLiveSelection(
            targetKind: targetProfile.kind,
            bypassesAXValueInsertion: bypassesAX
        )
        guard let liveElement,
              liveSelectedText(from: liveElement, allowRangeFallback: allowRangeFallback) == expectedSelectedText else {
            return clipboardFallbackOutcome(for: text)
        }
        if !allowsAXRangeMutation,
           !selectionMarkerRangeMatches(expected: deliveryTarget?.selectionMarkerRange, liveElement: liveElement) {
            return clipboardFallbackOutcome(for: text)
        }
        if allowsAXRangeMutation,
           let selectedRange,
           selectedRange.location >= 0,
           selectedRange.length > 0,
           let liveRange = copySelectedRangeAttribute(liveElement),
           liveRange.location != selectedRange.location || liveRange.length != selectedRange.length {
            return clipboardFallbackOutcome(for: text)
        }

        return await deliverWithOutcome(
            text: text,
            copyToClipboard: copyToClipboard,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            targetApplication: resolvedTarget,
            windowTitle: targetContext.windowTitle,
            browserURL: targetContext.browserURL,
            selectedRange: nil,
            expectedSelectedText: expectedSelectedText,
            deliveryMode: deliveryMode,
            deliveryTarget: deliveryTarget,
            isSelectionTransform: isSelectionTransform || !expectedSelectedText.isEmpty,
            onDispatch: onDispatch
        )
    }

    /// A copy made by the user during delivery always wins. History remains
    /// the recovery source when clipboard ownership has changed.
    @MainActor
    func copyRecoveryIfStillOwned(
        text: String,
        expectedChangeCount: Int?,
        pasteboard: NSPasteboard = .general,
        fallbackSnapshot: PasteboardSnapshot? = nil
    ) -> Bool {
        guard let expectedChangeCount, pasteboard.changeCount == expectedChangeCount else { return false }
        return write(text: text, to: pasteboard, transient: false, rollbackSnapshot: fallbackSnapshot)
    }

    @MainActor
    func diagnosticSnapshot() -> DiagnosticSnapshot {
        let frontmost = frontmostApplication()
        return DiagnosticSnapshot(
            accessibilityTrusted: AXIsProcessTrusted(),
            secureInputActive: isSecureInputActive(),
            blockingModifierFlagsRawValue: Self.blockingSyntheticInputModifierFlags(
                from: CGEventSource.flagsState(.combinedSessionState)
            ).rawValue,
            frontmostApplicationName: frontmost?.localizedName,
            frontmostBundleID: frontmost?.bundleIdentifier
        )
    }

    @MainActor
    func copy(text: String) -> Bool {
        write(text: text, to: self.pasteboard, transient: false)
    }

    @MainActor
    func copyPlainText(_ text: String) -> Bool {
        write(text: text, to: self.pasteboard, transient: false, renderMarkdownLinks: false)
    }

    @MainActor
    func copyIfEnabled(text: String, isEnabled: Bool) -> Bool {
        guard isEnabled else { return false }
        return copy(text: text)
    }

    @MainActor
    func captureSelectedTextViaCopyShortcut(
        targetApplication: NSRunningApplication?,
        windowTitle: String? = nil,
        browserURL: String? = nil
    ) async -> String? {
        guard let resolvedTargetApplication = resolveTargetApplication(preferred: targetApplication) else {
            return nil
        }

        if !isFrontmost(resolvedTargetApplication) {
            _ = resolvedTargetApplication.activate(options: [.activateAllWindows])
            _ = await DeliveryReadiness.wait(timeout: targetActivationDelay) {
                self.isFrontmost(resolvedTargetApplication)
            }
            guard isFrontmost(resolvedTargetApplication) else {
                debugLog("Target app failed to become frontmost before copy-shortcut selection capture")
                return nil
            }
        }

        guard ensureAccessibilityForInput() else {
            debugLog("Accessibility permission missing for copy-shortcut selection capture")
            return nil
        }

        let pasteboard = self.pasteboard
        guard case .captured(let snapshot) = snapshotPasteboardOutcome(pasteboard) else {
            debugLog("Skipping copy-shortcut selection capture: existing clipboard cannot be safely restored")
            return nil
        }
        let initialChangeCount = pasteboard.changeCount
        guard await simulateCmdC(expectedTargetApplication: resolvedTargetApplication) else {
            return nil
        }

        let targetProfile = TextInputTargetProfile(
            bundleID: resolvedTargetApplication.bundleIdentifier,
            windowTitle: windowTitle,
            browserURL: browserURL,
            bundleURL: resolvedTargetApplication.bundleURL
        )
        try? await Task.sleep(for: selectionCopyDelay(for: targetProfile))

        let copiedText = pasteboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let updatedChangeCount = pasteboard.changeCount
        if updatedChangeCount != initialChangeCount {
            restorePasteboard(pasteboard, snapshot: snapshot)
        }

        guard updatedChangeCount != initialChangeCount,
              let copiedText,
              !copiedText.isEmpty else {
            return nil
        }

        return copiedText
    }

    @MainActor
    func sendReturn(
        expectedTargetApplication: NSRunningApplication? = nil,
        targetGuard: (@MainActor () -> Bool)? = nil,
        ownershipGuard: (@MainActor () -> Bool)? = nil
    ) async -> Bool {
        guard !isSecureInputActive() else {
            lastDeliveryFailure = .secureInputActive
            return false
        }
        guard ownershipGuard?() ?? true else {
            return false
        }
        guard targetGuard?() ?? true else {
            lastDeliveryFailure = .destinationChanged
            return false
        }
        guard syntheticInputTargetIsCurrent(expectedTargetApplication) else {
            lastDeliveryFailure = .targetActivationFailed
            return false
        }

        await waitForSyntheticInputModifiersToSettle()
        guard !Task.isCancelled else { return false }
        guard ownershipGuard?() ?? true else {
            return false
        }
        guard targetGuard?() ?? true else {
            lastDeliveryFailure = .destinationChanged
            return false
        }
        guard syntheticInputTargetIsCurrent(expectedTargetApplication) else {
            lastDeliveryFailure = .targetActivationFailed
            return false
        }
        guard !isSecureInputActive() else {
            lastDeliveryFailure = .secureInputActive
            return false
        }

        if let postReturn = syntheticInputHooks?.postReturnKey {
            return postReturn()
        }

        let src = Self.syntheticKeyboardEventSource()
        guard let keyDown = CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: src, virtualKey: 36, keyDown: false)
        else { return false }

        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        return true
    }

    @MainActor
    private func pasteWithOutcome(
        text: String,
        deliveryAttemptID: UUID,
        restoreClipboard: Bool,
        autoSend: Bool,
        captureReceipt: Bool,
        targetApplication: NSRunningApplication?,
        windowTitle: String?,
        browserURL: String?,
        selectedRange: SelectionRange? = nil,
        expectedSelectedText: String? = nil,
        deliveryMode: PasteDeliveryMode,
        isSelectionTransform: Bool = false
    ) async -> DeliveryOutcome {
        guard !Task.isCancelled else {
            return DeliveryOutcome(
                delivered: false,
                receipt: nil,
                deliveryAttemptID: deliveryAttemptID,
                requestedText: text
            )
        }
        guard !text.isEmpty else {
            return DeliveryOutcome(
                delivered: true,
                receipt: nil,
                deliveryAttemptID: deliveryAttemptID,
                requestedText: text,
                effectiveInsertedText: text
            )
        }
        lastDeliveryFailure = nil
        lastDeliveryUnconfirmedReason = nil
        activatedTargetDuringDelivery = false
        restoredSelectionDuringDelivery = false
        accessibilityWriteIgnoredDuringDelivery = false
        keyboardReadbackDuringDelivery = nil

        let resolvedTargetApplication = activeDeliveryTarget?.application ?? resolveTargetApplication(preferred: targetApplication)
        let targetContext = Self.resolvedTargetContext(
            windowTitle: windowTitle,
            browserURL: browserURL,
            deliveryTarget: activeDeliveryTarget
        )
        let effectiveWindowTitle = targetContext.windowTitle
        let effectiveBrowserURL = targetContext.browserURL
        let containsMarkdownLinks = Self.containsMarkdownLinks(text)

        if let failure = deliveryTargetFailure() {
            lastDeliveryFailure = failure
            return DeliveryOutcome(delivered: false, receipt: nil, deliveryAttemptID: deliveryAttemptID, requestedText: text)
        }

        if let resolvedTargetApplication,
           !isFrontmost(resolvedTargetApplication) {
            activatedTargetDuringDelivery = true
            _ = resolvedTargetApplication.activate(options: [.activateAllWindows])
            _ = await DeliveryReadiness.wait(timeout: targetActivationDelay) {
                self.isFrontmost(resolvedTargetApplication)
            }

            guard isFrontmost(resolvedTargetApplication) else {
                debugLog("Target app failed to become frontmost before paste")
                lastDeliveryFailure = .targetActivationFailed
                return DeliveryOutcome(
                    delivered: false,
                    receipt: nil,
                    deliveryAttemptID: deliveryAttemptID,
                    requestedText: text
                )
            }
        }

        guard !Task.isCancelled else {
            return DeliveryOutcome(
                delivered: false,
                receipt: nil,
                deliveryAttemptID: deliveryAttemptID,
                requestedText: text
            )
        }

        guard ensureAccessibilityForInput() else {
            debugLog("Accessibility permission missing for text delivery (stale: \(lastDeliveryFailure == .accessibilityPermissionStale))")
            return DeliveryOutcome(
                delivered: false,
                receipt: nil,
                deliveryAttemptID: deliveryAttemptID,
                requestedText: text
            )
        }

        let bundleID = resolvedTargetApplication?.bundleIdentifier
        let targetProfile = TextInputTargetProfile(
            bundleID: bundleID,
            windowTitle: effectiveWindowTitle,
            browserURL: effectiveBrowserURL,
            bundleURL: resolvedTargetApplication?.bundleURL
        )
        lastDeliveryTargetProfile = targetProfile
        let isCodexTarget = targetProfile.kind == .codexApp
        let requiresVerifiedKeyboardDelivery = targetProfile.requiresVerifiedKeyboardDelivery

        let isSelfTargeting = resolvedTargetApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier
        let bypassesAXValueInsertion = deliveryMode == .accessibility
            ? false
            : targetProfile.bypassesAXValueInsertion || isSelfTargeting
        let restoreCFRange = selectedRange.map { CFRange(location: $0.location, length: $0.length) }

        if isCodexTarget {
            debugLog(
                "[CodexDeliveryDebug] prepare bundleID=\(bundleID ?? "nil") selectedRange=\(describe(selectedRange)) " +
                "containsMarkdownLinks=\(containsMarkdownLinks) bypassAX=\(bypassesAXValueInsertion) " +
                "verifyKeyboard=\(requiresVerifiedKeyboardDelivery) selfTarget=\(isSelfTargeting)"
            )
        }

        if Self.shouldRestoreSelectionRangeForKeyboardDelivery(
            containsMarkdownLinks: containsMarkdownLinks,
            bypassesAXValueInsertion: bypassesAXValueInsertion,
            selectedRange: selectedRange
        ) {
            let restored = restoreSelectionRangeForKeyboardDelivery(
                restoreCFRange,
                targetApplication: resolvedTargetApplication
            )
            restoredSelectionDuringDelivery = restored
            if isCodexTarget {
                debugLog("[CodexDeliveryDebug] prePasteSelectionRestore restored=\(restored)")
            }
        } else if isCodexTarget {
            debugLog("[CodexDeliveryDebug] prePasteSelectionRestore skipped")
        }

        let effectiveSelectionTransform = isSelectionTransform || selectedRange != nil

        // Smart spacing: prepend a space when the cursor sits directly after
        // non-whitespace text (e.g. consecutive dictation pastes).
        // Also lowercases the first letter when continuing mid-sentence.
        // Skip for selection transforms and AX-bypassed targets.
        let smartSpacedText = !effectiveSelectionTransform && !bypassesAXValueInsertion
            ? applySmartSpacing(
                to: text,
                for: resolvedTargetApplication,
                bundleID: bundleID,
                windowTitle: effectiveWindowTitle,
                browserURL: effectiveBrowserURL
            )
            : text
        let plainText = Self.effectiveInsertedPlainText(afterSmartSpacing: smartSpacedText)
        deliveryClipboardText = smartSpacedText
        // The verification snapshot, the correction snapshot and the AX
        // write all start from the same focused-element walk. Nothing below
        // suspends before the write, so one walk serves all three instead of
        // repeating dozens of AX round trips ahead of the paste.
        var resolvedFocusedCandidates: FocusedInputCandidates??
        func focusedCandidates() -> FocusedInputCandidates? {
            if let resolved = resolvedFocusedCandidates { return resolved }
            let resolved = focusedInputCandidates(for: resolvedTargetApplication)
            resolvedFocusedCandidates = .some(resolved)
            return resolved
        }
        // Skip snapshot for AX-unreliable targets unless the profile
        // explicitly requires verified keyboard delivery.
        let readbackExpected = Self.shouldCaptureVerificationSnapshot(
            bypassesAXValueInsertion: bypassesAXValueInsertion,
            requiresVerifiedKeyboardDelivery: requiresVerifiedKeyboardDelivery,
            isSelfTargeting: isSelfTargeting
        )
        let strategyKey = DeliveryStrategyMemory.Key(bundleID: bundleID, browserURL: effectiveBrowserURL)
        let verificationSnapshot: TextInputSnapshot? = readbackExpected
            ? focusedTextSnapshot(
                candidates: focusedCandidates(),
                bundleID: bundleID,
                windowTitle: effectiveWindowTitle,
                browserURL: effectiveBrowserURL
            )
            : nil
        // Some web editors deliberately bypass AX writes but still expose a
        // stable read-only element. Capture that exact element for correction
        // attribution without making delivery verification mandatory.
        let correctionReceiptSnapshot = captureReceipt ? (verificationSnapshot ?? (
            Self.shouldCaptureCorrectionReceiptSnapshot(
                bypassesCorrectionReadback: targetProfile.bypassesCorrectionReadback,
                isSelfTargeting: isSelfTargeting
            )
                ? focusedTextSnapshot(
                    candidates: focusedCandidates(),
                    bundleID: bundleID,
                    windowTitle: effectiveWindowTitle,
                    browserURL: effectiveBrowserURL
                )
                : nil
        )) : nil
        let axInsertionAttempt: AXInsertionAttempt
        let profileAllowsAXInsertion = Self.shouldAttemptAccessibilityDelivery(
            deliveryMode: deliveryMode,
            bypassesAXValueInsertion: bypassesAXValueInsertion,
            containsMarkdownLinks: containsMarkdownLinks
        )
        // A target that keeps ignoring AX writes costs the AX settle budget
        // on every delivery before the paste the user is waiting for. Only
        // the plain automatic path may skip: an explicit Accessibility mode
        // and selection transforms depend on the AX write itself.
        let learnsAXStrategy = Self.shouldLearnAccessibilityWriteStrategy(
            deliveryMode: deliveryMode,
            isSelectionTransform: effectiveSelectionTransform
        )
        // Secure Event Input blocks ⌘V but not an AX write, so the write is
        // never skipped while it is on.
        let skipsIgnoredAXWrite = profileAllowsAXInsertion && learnsAXStrategy
            && !isSecureInputActive()
            && !strategyMemory.shouldAttemptAccessibilityWrite(for: strategyKey)
        let shouldAttemptAXInsertion = profileAllowsAXInsertion && !skipsIgnoredAXWrite

        guard !Task.isCancelled else {
            return DeliveryOutcome(
                delivered: false,
                receipt: nil,
                deliveryAttemptID: deliveryAttemptID,
                requestedText: text
            )
        }
        if let failure = deliveryTargetFailure() {
            lastDeliveryFailure = failure
            return DeliveryOutcome(delivered: false, receipt: nil, deliveryAttemptID: deliveryAttemptID, requestedText: text)
        }
        if !shouldAttemptAXInsertion {
            if skipsIgnoredAXWrite {
                debugLog("Skipping AX insertion: \(bundleID ?? "target") ignored recent AX writes")
            }
            if isCodexTarget {
                debugLog(
                    "[CodexDeliveryDebug] skippingAXInsertion reason=" +
                    (bypassesAXValueInsertion ? "bypass" : "delivery_mode")
                )
            }
            axInsertionAttempt = AXInsertionAttempt(baselineSnapshot: nil, usedAXInsertion: false)
        } else {
            axInsertionAttempt = insertIntoFocusedTextInput(
                plainText,
                candidates: focusedCandidates(),
                targetApplication: resolvedTargetApplication,
                restoreSelectedRange: restoreCFRange
            )
            if axInsertionAttempt.usedAXInsertion { dispatchObserver?() }
            if isCodexTarget {
                debugLog("[CodexDeliveryDebug] attemptedAXInsertion usedAX=\(axInsertionAttempt.usedAXInsertion)")
            }
        }

        let prefersDirectTyping = Self.shouldUseDirectTyping(
            deliveryMode: deliveryMode,
            targetPrefersDirectTyping: targetProfile.prefersDirectTyping,
            containsMarkdownLinks: containsMarkdownLinks
        )
        if isCodexTarget {
            let baselineKind = axInsertionAttempt.baselineSnapshot != nil || verificationSnapshot != nil ? "present" : "missing"
            let method = prefersDirectTyping ? "directTyping" : "pasteShortcut"
            debugLog("[CodexDeliveryDebug] keyboardDelivery method=\(method) baselineSnapshot=\(baselineKind)")
        }
        let success = await deliverText(
            text: plainText,
            pasteText: smartSpacedText,
            bundleID: bundleID,
            windowTitle: effectiveWindowTitle,
            browserURL: effectiveBrowserURL,
            targetApplication: resolvedTargetApplication,
            baselineSnapshot: axInsertionAttempt.baselineSnapshot ?? verificationSnapshot,
            advisoryBaselineSnapshot: correctionReceiptSnapshot,
            usedAXInsertion: axInsertionAttempt.usedAXInsertion,
            prefersDirectTyping: prefersDirectTyping,
            requiresVerifiedDelivery: requiresVerifiedKeyboardDelivery,
            restoreClipboard: restoreClipboard,
            deliveryMode: deliveryMode,
            readbackExpected: readbackExpected,
            isSelfTargeting: isSelfTargeting,
            strategyKey: strategyKey,
            learnsAXStrategy: learnsAXStrategy,
            isSelectionTransform: effectiveSelectionTransform,
            bypassesAXValueInsertion: bypassesAXValueInsertion,
            targetKind: targetProfile.kind,
            expectedSelectedText: expectedSelectedText,
            restoreSelectedRange: restoreCFRange
        )
        if let observation = Self.keyboardPathObservation(
            learnsAXStrategy: learnsAXStrategy,
            accessibilityWriteIgnored: accessibilityWriteIgnoredDuringDelivery,
            accessibilityWriteSkipped: skipsIgnoredAXWrite,
            keyboardReadback: keyboardReadbackDuringDelivery,
            delivered: success
        ) {
            strategyMemory.record(observation, for: strategyKey)
        }

        let deliveryEvidence = success ? captureDeliveryEvidence(
            baselineSnapshot: axInsertionAttempt.baselineSnapshot
                ?? correctionReceiptSnapshot
                ?? verificationSnapshot,
            targetApplication: resolvedTargetApplication,
            bundleID: bundleID,
            windowTitle: effectiveWindowTitle,
            browserURL: effectiveBrowserURL,
            retainReceipt: captureReceipt
        ) : nil

        if success {
            // Use plainText (no markdown-link syntax) since that's what the
            // cursor will read back from AX on the next paste.
            lastInsertion = SmartInsertionSpacing.LastDelivery(
                deliveredText: plainText,
                target: SmartInsertionSpacing.Target(
                    bundleID: bundleID,
                    windowTitle: effectiveWindowTitle,
                    browserURL: effectiveBrowserURL
                )
            )
        }

        if isCodexTarget {
            debugLog("[CodexDeliveryDebug] deliveryResult success=\(success)")
        }

        var sent = false
        if success, autoSend {
            await syntheticInputSleep(sendDelay(for: targetProfile))
            if !Task.isCancelled && !activeDeliveryAbortedForSessionChange {
                sent = await sendReturn(expectedTargetApplication: resolvedTargetApplication)
            }
        }

        return DeliveryOutcome(
            delivered: success,
            sent: sent,
            partiallyDelivered: lastDeliveryFailure == .partialDelivery,
            receipt: deliveryEvidence?.receipt,
            targetProcessIdentifier: resolvedTargetApplication?.processIdentifier,
            targetBundleIdentifier: resolvedTargetApplication?.bundleIdentifier,
            deliveryAttemptID: deliveryAttemptID,
            requestedText: text,
            effectiveInsertedText: success ? plainText : nil,
            targetObservedSettledText: deliveryEvidence?.targetObservedSettledText,
            deliveryAttribution: deliveryEvidence?.attribution,
            verification: DeliveryRecoveryPolicy.verification(
                delivered: success,
                unconfirmedReason: lastDeliveryUnconfirmedReason,
                onboardingCompleted: isOnboardingComplete()
            ),
            unconfirmedReason: lastDeliveryUnconfirmedReason
        )
    }

    // MARK: - Fallback: direct Unicode injection

    /// Injects text character by character using CGEventKeyboardSetUnicodeString.
    /// Slower but works in apps that intercept Cmd+V.
    @MainActor
    func typeText(
        _ text: String,
        bundleID: String? = nil,
        targetApplication: NSRunningApplication? = nil,
        preDispatchCheck: (() -> Bool)? = nil,
        interChunkFocusCheck: (@MainActor () -> Bool)? = nil
    ) async -> Bool {
        if !deliveryInProgress { activeDeliveryAbortedForSessionChange = false }
        guard !isSecureInputActive() else {
            lastDeliveryFailure = .secureInputActive
            return false
        }

        await waitForSyntheticInputModifiersToSettle()
        guard !Task.isCancelled else { return false }
        guard syntheticInputTargetIsCurrent(targetApplication) else {
            lastDeliveryFailure = .targetActivationFailed
            return false
        }

        let chunks = text.chunked(into: typingChunkSize(for: bundleID))
        // Posts one chunk: through the test hooks, or as Unicode key events.
        let postChunk: (Int) -> Void
        if let directTypingHooks {
            postChunk = { index in directTypingHooks.postChunk(chunks[index]) }
        } else {
            let src = Self.syntheticDirectTypingEventSource()
            let events: [(CGEvent, CGEvent)] = chunks.compactMap { chunk in
                let chars = Array(chunk.utf16)
                guard let keyDown = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: true),
                      let keyUp = CGEvent(keyboardEventSource: src, virtualKey: 0, keyDown: false)
                else {
                    return nil
                }

                keyDown.keyboardSetUnicodeString(stringLength: chars.count, unicodeString: chars)
                keyDown.setIntegerValueField(.eventSourceUserData, value: Self.syntheticDirectTypingEventUserData)
                keyUp.setIntegerValueField(.eventSourceUserData, value: Self.syntheticDirectTypingEventUserData)
                return (keyDown, keyUp)
            }
            guard events.count == chunks.count else {
                debugLog("CGEvent creation failed for Unicode typing (source \(src == nil ? "unavailable" : "ok"))")
                return false
            }
            postChunk = { index in
                events[index].0.post(tap: .cghidEventTap)
                events[index].1.post(tap: .cghidEventTap)
            }
        }

        guard !chunks.isEmpty else { return true }
        guard !Task.isCancelled, !activeDeliveryAbortedForSessionChange else { return false }
        guard syntheticInputTargetIsCurrent(targetApplication) else {
            lastDeliveryFailure = .targetActivationFailed
            return false
        }
        guard !isSecureInputActive() else {
            lastDeliveryFailure = .secureInputActive
            return false
        }
        if let preDispatchCheck, !preDispatchCheck() {
            lastDeliveryFailure = .destinationChanged
            return false
        }

        let activityTracker = makeDirectTypingActivityTracker(chunkCount: chunks.count)
        defer { activityTracker.stop() }
        let hasPhysicalActivity = activityTracker.hasPhysicalActivity

        // The first chunk is the commit point and is posted synchronously. Only
        // after that irreversible event do we shield the remainder from caller
        // cancellation so pacing cannot collapse and make the target drop text.
        // A change of signed-in account still stops it.
        postChunk(0)
        guard chunks.count > 1 else { return true }

        let typingSleep = directTypingHooks?.sleep
        let deliveryTask = Task { @MainActor in
            let interChunkDelay = self.typingInterChunkDelay(for: bundleID)
            for index in 1..<chunks.count {
                if let typingSleep {
                    await typingSleep(interChunkDelay)
                } else {
                    try? await Task.sleep(for: interChunkDelay)
                }
                guard !Task.isCancelled,
                      !self.activeDeliveryAbortedForSessionChange,
                      self.syntheticInputTargetIsCurrent(targetApplication),
                      interChunkFocusCheck?() ?? true,
                      !hasPhysicalActivity(),
                      !self.isSecureInputActive() else {
                    self.lastDeliveryFailure = .partialDelivery
                    return false
                }
                postChunk(index)
            }
            return true
        }
        activeDirectTypingTask = deliveryTask
        defer { activeDirectTypingTask = nil }
        return await deliveryTask.value
    }

    private struct DirectTypingActivityTracker {
        let hasPhysicalActivity: @MainActor () -> Bool
        let stop: @MainActor () -> Void
    }

    @MainActor
    private func makeDirectTypingActivityTracker(chunkCount: Int) -> DirectTypingActivityTracker {
        if let directTypingHooks {
            return DirectTypingActivityTracker(
                hasPhysicalActivity: { directTypingHooks.sawUserActivity?() ?? false },
                stop: {}
            )
        }
        guard chunkCount > 1 else {
            return DirectTypingActivityTracker(hasPhysicalActivity: { false }, stop: {})
        }
        let activityLock = OSAllocatedUnfairLock(initialState: false)
        let recordPhysicalActivity: (NSEvent) -> Void = { event in
            let userData = event.cgEvent?.getIntegerValueField(.eventSourceUserData)
            guard !Self.isOwnSyntheticDirectTypingEvent(
                eventType: event.type,
                cgEventUserData: userData
            ) else {
                return
            }
            activityLock.withLock { $0 = true }
        }
        let events: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown]
        var monitors: [Any] = []
        if let global = NSEvent.addGlobalMonitorForEvents(matching: events, handler: recordPhysicalActivity) {
            monitors.append(global)
        }
        if let local = NSEvent.addLocalMonitorForEvents(matching: events, handler: { event in
            recordPhysicalActivity(event)
            return event
        }) {
            monitors.append(local)
        }
        return DirectTypingActivityTracker(
            hasPhysicalActivity: { activityLock.withLock { $0 } },
            stop: {
                for monitor in monitors {
                    NSEvent.removeMonitor(monitor)
                }
            }
        )
    }

    private func insertIntoFocusedTextInput(
        _ text: String,
        candidates focusedCandidates: FocusedInputCandidates?,
        targetApplication: NSRunningApplication?,
        restoreSelectedRange: CFRange? = nil
    ) -> AXInsertionAttempt {
        guard let targetApplication else {
            return AXInsertionAttempt(baselineSnapshot: nil, usedAXInsertion: false)
        }

        guard let focusedCandidates else {
            debugLog("No focused AX element for \(targetApplication.bundleIdentifier ?? targetApplication.localizedName ?? "unknown")")
            return AXInsertionAttempt(baselineSnapshot: nil, usedAXInsertion: false)
        }

        let focusedElement = focusedCandidates.focusedElement
        for candidate in focusedCandidates.candidates {
            // A selection transform restores the dictation-start range immediately
            // before insertion. Anchor the receipt to that effective range rather
            // than the cursor position observed after ASR completed.
            let baselineSnapshot = textSnapshot(for: candidate).map { snapshot in
                TextInputSnapshot(
                    element: snapshot.element,
                    value: snapshot.value,
                    selectedRange: restoreSelectedRange ?? snapshot.selectedRange,
                    targetFingerprint: targetFingerprint(
                        for: snapshot.element,
                        selectedRange: restoreSelectedRange ?? snapshot.selectedRange
                    ),
                    elementIdentity: snapshot.elementIdentity
                )
            }
            if tryInsertText(text, into: candidate, focusedElement: focusedElement, restoreSelectedRange: restoreSelectedRange) {
                debugLog("Inserted text via AX into \(describe(candidate))")
                return AXInsertionAttempt(
                    baselineSnapshot: baselineSnapshot,
                    usedAXInsertion: true
                )
            }
        }

        debugLog("AX insertion failed for all candidates in \(targetApplication.bundleIdentifier ?? targetApplication.localizedName ?? "unknown")")
        return AXInsertionAttempt(baselineSnapshot: nil, usedAXInsertion: false)
    }

    private func tryInsertText(
        _ text: String,
        into candidate: TextInputCandidate,
        focusedElement: AXUIElement,
        restoreSelectedRange: CFRange? = nil
    ) -> Bool {
        guard candidate.supportsAXValueInsertion else {
            return false
        }

        // If a selection range was captured at dictation start, verify it is
        // active (or restore it) BEFORE writing `kAXSelectedTextAttribute` so a
        // rejected range write never overwrites a shifted selection.
        var rangeReadyForSelectedTextWrite = true
        if var range = restoreSelectedRange {
            let alreadySelected = candidate.selectedRange.map {
                $0.location == range.location && $0.length == range.length
            } ?? false
            if !alreadySelected {
                if let rangeValue = AXValueCreate(.cfRange, &range) {
                    rangeReadyForSelectedTextWrite = setSelectedTextRange(rangeValue, in: candidate.element)
                } else {
                    rangeReadyForSelectedTextWrite = false
                }
            }
        }

        // Prefer kAXSelectedTextAttribute — replaces the current selection (or
        // inserts at cursor when there is no selection) without touching the full
        // field value. This lets the app own cursor placement, which avoids the
        // common failure mode where setting kAXValueAttribute resets the cursor
        // to position 0.
        if rangeReadyForSelectedTextWrite,
           isAttributeSettable(candidate.element, attribute: kAXSelectedTextAttribute as CFString) {
            let setResult = setAccessibilityAttribute(
                candidate.element,
                kAXSelectedTextAttribute as CFString,
                text as CFTypeRef
            )
            if setResult == .success {
                debugLog("Inserted text via AX selectedText into \(describe(candidate))")
                return true
            }
            debugLog("AX selectedText set failed for \(describe(candidate)) — falling back to value replacement")
        }

        // Fall back: reconstruct the full string and set kAXValueAttribute, then
        // manually reposition the cursor.
        guard candidate.hasReliableValue else {
            debugLog("Skipping AX full-value replacement for \(describe(candidate)) — value read was unreliable")
            return false
        }
        let replacement = applyingInsertion(
            to: candidate.insertionBaseValue,
            selectedRange: restoreSelectedRange ?? candidate.insertionSelectedRange,
            insertedText: text
        )

        let setResult = setAccessibilityAttribute(
            candidate.element,
            kAXValueAttribute as CFString,
            replacement.text as CFTypeRef
        )
        guard setResult == .success else {
            debugLog("AX set value failed for \(describe(candidate)) with result \(setResult.rawValue)")
            return false
        }

        setInsertionPoint(
            in: candidate.element,
            utf16Location: replacement.cursorLocation,
            documentLength: replacement.text.utf16.count
        )
        if CFHash(candidate.element) != CFHash(focusedElement) {
            setInsertionPoint(
                in: focusedElement,
                utf16Location: replacement.cursorLocation,
                documentLength: replacement.text.utf16.count
            )
        }
        return true
    }

    private struct AXElementNode: Hashable {
        let element: AXUIElement

        func hash(into hasher: inout Hasher) {
            hasher.combine(CFHash(element))
        }

        static func == (lhs: AXElementNode, rhs: AXElementNode) -> Bool {
            CFEqual(lhs.element, rhs.element)
        }
    }

    static func restoreSelectionRangeIncrementally<Node: Hashable>(
        focusedNode: Node?,
        now: () -> ContinuousClock.Instant = { .now },
        deadline: ContinuousClock.Instant,
        isDirectTextInput: (Node) -> Bool,
        childrenOf: (Node) -> [Node],
        parentOf: (Node) -> Node?,
        windows: () -> [Node],
        tryRestore: (Node) -> Bool
    ) -> Bool {
        var visited = Set<Node>()

        if let focusedNode {
            guard now() < deadline else { return false }
            visited.insert(focusedNode)
            if tryRestore(focusedNode) {
                return true
            }

            // Probe shallow descendants incrementally by BFS level before
            // spending budget on deeper nodes or ancestors.
            var queue: [(node: Node, depth: Int)] = [(focusedNode, 0)]
            var queueIndex = 0
            while queueIndex < queue.count, now() < deadline {
                let (current, depth) = queue[queueIndex]
                queueIndex += 1
                guard depth < 3 else { continue }
                for child in childrenOf(current) {
                    guard now() < deadline else { return false }
                    guard visited.insert(child).inserted else { continue }
                    if now() < deadline, isDirectTextInput(child),
                       now() < deadline, tryRestore(child) {
                        return true
                    }
                    if depth + 1 < 3 {
                        queue.append((child, depth + 1))
                    }
                }
            }

            var ancestor: Node = focusedNode
            for _ in 1...4 {
                guard now() < deadline,
                      let parent = parentOf(ancestor) else {
                    break
                }
                ancestor = parent
                guard visited.insert(parent).inserted else { continue }
                guard now() < deadline else { return false }
                if isDirectTextInput(parent),
                   now() < deadline,
                   tryRestore(parent) {
                    return true
                }
            }

            return false
        }

        func searchWindowTree(_ node: Node, depth: Int) -> Bool {
            guard depth <= 6, now() < deadline else { return false }
            guard visited.insert(node).inserted else { return false }
            if tryRestore(node) {
                return true
            }
            guard depth < 6, now() < deadline else { return false }
            for child in childrenOf(node) {
                guard now() < deadline else { return false }
                if searchWindowTree(child, depth: depth + 1) {
                    return true
                }
            }
            return false
        }

        guard now() < deadline else { return false }
        for window in windows() {
            guard now() < deadline else { return false }
            if searchWindowTree(window, depth: 0) {
                return true
            }
        }
        return false
    }

    private func restoreSelectionRangeForKeyboardDelivery(
        _ selectionRange: CFRange?,
        targetApplication: NSRunningApplication?
    ) -> Bool {
        guard let selectionRange,
              selectionRange.length > 0,
              let targetApplication else {
            return false
        }

        let deadline = ContinuousClock.now + Self.accessibilityTreeWalkBudget
        let axApp = makeApplicationAXElement(for: targetApplication.processIdentifier)
        let focusedNode = copyElementAttribute(axApp, kAXFocusedUIElementAttribute as CFString)
            .map(AXElementNode.init)
        if focusedNode == nil {
            debugLog("No focused AX element available; falling back to window-tree selection restore targets")
        }

        let restored = Self.restoreSelectionRangeIncrementally(
            focusedNode: focusedNode,
            deadline: deadline,
            isDirectTextInput: { node in
                guard ContinuousClock.now < deadline else { return false }
                let role = copyStringAttribute(node.element, kAXRoleAttribute as CFString)
                guard ContinuousClock.now < deadline else { return false }
                let subrole = copyStringAttribute(node.element, kAXSubroleAttribute as CFString)
                return isDirectTextInputRole(role: role, subrole: subrole)
            },
            childrenOf: { node in
                copyElementArrayAttribute(node.element, kAXChildrenAttribute as CFString, maxCount: 24)
                    .map(AXElementNode.init)
            },
            parentOf: { node in
                copyElementAttribute(node.element, kAXParentAttribute as CFString)
                    .map(AXElementNode.init)
            },
            windows: {
                copyElementArrayAttribute(axApp, kAXWindowsAttribute as CFString, maxCount: 4)
                    .map(AXElementNode.init)
            },
            tryRestore: { node in
                guard ContinuousClock.now < deadline else { return false }
                guard isAttributeSettable(node.element, attribute: kAXSelectedTextRangeAttribute as CFString) else {
                    return false
                }
                guard ContinuousClock.now < deadline else { return false }
                var range = selectionRange
                guard let rangeValue = AXValueCreate(.cfRange, &range) else {
                    return false
                }
                return AXUIElementSetAttributeValue(
                    node.element,
                    kAXSelectedTextRangeAttribute as CFString,
                    rangeValue
                ) == .success
            }
        )

        if restored {
            debugLog("Restored selection range via AX before keyboard delivery")
        } else {
            debugLog("Failed to restore selection range via AX before keyboard delivery")
        }
        return restored
    }

    private func isDirectTextInputRole(role: String?, subrole: String?) -> Bool {
        guard role == kAXTextFieldRole
            || role == kAXTextAreaRole
            || role == kAXComboBoxRole
            || subrole == "AXSearchField"
        else {
            return false
        }

        return true
    }

    private func setInsertionPoint(in element: AXUIElement, utf16Location: Int, documentLength: Int) {
        var selectedRange = CFRange(location: utf16Location, length: 0)
        guard let selectionValue = AXValueCreate(.cfRange, &selectedRange) else {
            return
        }

        setSelectedTextRange(selectionValue, in: element)

        let clampedDocumentLength = max(0, documentLength)
        guard clampedDocumentLength > 0 else { return }

        let revealLocation = min(
            max(0, utf16Location - 1),
            max(0, clampedDocumentLength - 1)
        )
        var visibleRange = CFRange(
            location: revealLocation,
            length: min(1, clampedDocumentLength - revealLocation)
        )
        guard let visibleRangeValue = AXValueCreate(.cfRange, &visibleRange) else {
            return
        }

        _ = setAccessibilityAttribute(
            element,
            kAXVisibleCharacterRangeAttribute as CFString,
            visibleRangeValue
        )
    }

    /// Every selection or caret change the AX write path makes goes through
    /// here, so a keyboard delivery that follows knows to let it settle.
    @discardableResult
    private func setSelectedTextRange(_ rangeValue: AXValue, in element: AXUIElement) -> Bool {
        restoredSelectionDuringDelivery = true
        return setAccessibilityAttribute(element, kAXSelectedTextRangeAttribute as CFString, rangeValue) == .success
    }

    private func setAccessibilityAttribute(
        _ element: AXUIElement,
        _ attribute: CFString,
        _ value: CFTypeRef
    ) -> AXError {
        if let accessibilityWriteHooks {
            return accessibilityWriteHooks.set(element, attribute as String)
        }
        return AXUIElementSetAttributeValue(element, attribute, value)
    }

    /// Runs the AX write exactly as a delivery does, against a field the
    /// caller describes instead of one found by walking a live AX tree.
    /// For tests, with `accessibilityWriteHooks` set.
    func attemptAccessibilityWrite(
        _ text: String,
        into element: AXUIElement,
        fieldValue: String,
        fieldSelectedRange: CFRange?,
        restoreSelectedRange: CFRange? = nil,
        hasReliableValue: Bool = true
    ) -> Bool {
        tryInsertText(
            text,
            into: TextInputCandidate(
                element: element,
                relation: .focused,
                role: kAXTextAreaRole,
                subrole: nil,
                value: fieldValue,
                hasReliableValue: hasReliableValue,
                placeholderValue: nil,
                selectedRange: fieldSelectedRange,
                isValueSettable: true
            ),
            focusedElement: element,
            restoreSelectedRange: restoreSelectedRange
        )
    }

    /// The ⌘V step of a delivery: settles first when this delivery activated
    /// the target or changed its selection over AX.
    @MainActor
    func postPasteShortcutForCurrentDelivery(
        expectedTargetApplication: NSRunningApplication?,
        preDispatchCheck: (() -> Bool)? = nil
    ) async -> Bool {
        await simulateCmdV(
            expectedTargetApplication: expectedTargetApplication,
            targetActivatedDuringDelivery: activatedTargetDuringDelivery,
            selectionRestoredDuringDelivery: restoredSelectionDuringDelivery,
            preDispatchCheck: preDispatchCheck
        )
    }

    // MARK: - CGEvent Cmd+V

    /// Returns `true` when accessibility is granted, `false` otherwise.
    /// Sets `lastDeliveryFailure` to distinguish first-time denial from a
    /// stale grant (macOS invalidated the permission after an app update
    /// because the code signature changed).
    private func ensureAccessibilityForInput() -> Bool {
        if AXIsProcessTrusted() {
            UserDefaults.standard.set(true, forKey: Self.accessibilityPreviouslyGrantedKey)
            return true
        }

        let decision = Self.accessibilityTrustDecision(
            previouslyGranted: UserDefaults.standard.bool(forKey: Self.accessibilityPreviouslyGrantedKey),
            hasPromptedThisLaunch: hasPromptedForAccessibility
        )
        lastDeliveryFailure = decision.failure

        // Re-run the trusted-with-options path once per launch so a stale
        // post-update grant still gets a chance to re-arm; after that, check
        // silently rather than throwing a system sheet at every dictation.
        let trusted: Bool
        if decision.presentsSystemPrompt {
            hasPromptedForAccessibility = true
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            trusted = AXIsProcessTrustedWithOptions(options)
        } else {
            trusted = AXIsProcessTrusted()
        }

        if trusted {
            UserDefaults.standard.set(true, forKey: Self.accessibilityPreviouslyGrantedKey)
            lastDeliveryFailure = nil
        }
        return trusted
    }

    @MainActor
    private func deliverText(
        text: String,
        pasteText: String,
        bundleID: String?,
        windowTitle: String?,
        browserURL: String?,
        targetApplication: NSRunningApplication?,
        baselineSnapshot: TextInputSnapshot?,
        advisoryBaselineSnapshot: TextInputSnapshot?,
        usedAXInsertion: Bool,
        prefersDirectTyping: Bool,
        requiresVerifiedDelivery: Bool,
        restoreClipboard: Bool,
        deliveryMode: PasteDeliveryMode,
        readbackExpected: Bool,
        isSelfTargeting: Bool,
        strategyKey: DeliveryStrategyMemory.Key?,
        learnsAXStrategy: Bool,
        isSelectionTransform: Bool = false,
        bypassesAXValueInsertion: Bool = false,
        targetKind: TextInputTargetProfile.Kind = .unknown,
        expectedSelectedText: String? = nil,
        restoreSelectedRange: CFRange? = nil
    ) async -> Bool {
        guard !Task.isCancelled else { return false }
        func noteDispatchWithoutReadback(hadAdvisorySnapshot: Bool = false) {
            lastDeliveryUnconfirmedReason = Self.missingReadbackReason(
                readbackExpected: readbackExpected,
                hadAdvisorySnapshot: hadAdvisorySnapshot,
                isSelfTargeting: isSelfTargeting
            )
        }
        if deliveryMode == .accessibility {
            guard usedAXInsertion else {
                debugLog("Accessibility delivery requested but no writable focused text input was found")
                lastDeliveryFailure = .deliveryUnverified
                return false
            }

            let verified = await verifyDelivery(
                of: text,
                baselineSnapshot: baselineSnapshot,
                targetApplication: targetApplication,
                method: .accessibility,
                requiresVerifiedDelivery: true,
                bundleID: bundleID,
                windowTitle: windowTitle,
                browserURL: browserURL
            )
            if verified {
                return true
            }

            debugLog("Accessibility delivery requested but insertion was unverified")
            lastDeliveryFailure = .deliveryUnverified
            return false
        }

        // If AX insertion already set the value, verify it actually took effect.
        // Only fall through to keyboard delivery if the element value is unchanged
        // (meaning the app ignored the AX set).
        if usedAXInsertion {
            let verified = await verifyDelivery(
                of: text,
                baselineSnapshot: baselineSnapshot,
                targetApplication: targetApplication,
                method: .accessibility,
                requiresVerifiedDelivery: requiresVerifiedDelivery,
                bundleID: bundleID,
                windowTitle: windowTitle,
                browserURL: browserURL
            )
            if verified {
                if learnsAXStrategy, lastDeliveryUnconfirmedReason == nil {
                    strategyMemory.record(.accessibilityWriteLanded, for: strategyKey)
                }
                return true
            }
            accessibilityWriteIgnoredDuringDelivery = true
            debugLog("AX insertion unverified — falling through to keyboard delivery")
        }

        if isSelectionTransform,
           !bypassesAXValueInsertion,
           !restoredSelectionDuringDelivery,
           let restoreSelectedRange,
           restoreSelectedRange.length > 0,
           restoreSelectionRangeForKeyboardDelivery(
               restoreSelectedRange,
               targetApplication: targetApplication
           ) {
            restoredSelectionDuringDelivery = true
        }

        var preDispatchSelectionCheck: (() -> Bool)? = nil
        var interChunkSelectionFocusCheck: (@MainActor () -> Bool)? = nil
        if SelectionReplacementSafety.requiresLiveSelectionCheckBeforeKeyboardDispatch(
            targetKind: targetKind,
            bypassesAXValueInsertion: bypassesAXValueInsertion,
            isSelectionTransform: isSelectionTransform,
            expectedSelectedText: expectedSelectedText
        ), let expectedSelectedText {
            let verifyOfficeSelection: () -> Bool = {
                guard let currentField = self.currentMatchingFocusedField(
                    for: targetApplication ?? self.activeDeliveryTarget?.application,
                    capturedField: self.activeDeliveryTarget?.field
                ) else {
                    return false
                }
                let currentSelection = self.liveSelectedText(
                    from: currentField,
                    allowRangeFallback: false
                )
                let identityMatches = self.selectionMarkerRangeMatches(
                    expected: self.activeDeliveryTarget?.selectionMarkerRange,
                    liveElement: currentField
                )
                return SelectionReplacementSafety.liveSelectionMatches(
                    liveSelectedText: currentSelection,
                    expectedSelectedText: expectedSelectedText,
                    selectionIdentityMatches: identityMatches
                )
            }
            guard verifyOfficeSelection() else {
                debugLog("Selection changed or unreadable before Office rewrite dispatch — keeping rewrite on clipboard")
                lastDeliveryFailure = .destinationChanged
                return false
            }
            preDispatchSelectionCheck = verifyOfficeSelection
            interChunkSelectionFocusCheck = {
                self.currentMatchingFocusedField(
                    for: targetApplication ?? self.activeDeliveryTarget?.application,
                    capturedField: self.activeDeliveryTarget?.field
                ) != nil
            }
        }

        // Apps that prefer character-by-character typing (e.g. apps that
        // intercept Cmd+V for other purposes).
        if prefersDirectTyping {
            debugLog("Using direct typing for target \(bundleID ?? "unknown")")
            let typed = await typeText(
                text,
                bundleID: bundleID,
                targetApplication: targetApplication,
                preDispatchCheck: preDispatchSelectionCheck,
                interChunkFocusCheck: interChunkSelectionFocusCheck
            )
            guard typed else { return false }
            dispatchObserver?()
            guard let baselineSnapshot else {
                if requiresVerifiedDelivery {
                    debugLog("Direct typing posted without verification baseline")
                    lastDeliveryFailure = .deliveryUnverified
                    return false
                }
                guard unverifiedDeliveryStayedOnTarget(targetApplication, bundleID: bundleID, method: "Direct typing") else {
                    lastDeliveryFailure = .deliveryUnverified
                    return false
                }
                noteDispatchWithoutReadback()
                return true
            }

            let verified = await verifyDelivery(
                of: text,
                baselineSnapshot: baselineSnapshot,
                targetApplication: targetApplication,
                method: .directTyping,
                requiresVerifiedDelivery: requiresVerifiedDelivery,
                bundleID: bundleID,
                windowTitle: windowTitle,
                browserURL: browserURL
            )
            if verified {
                return true
            }

            debugLog("Direct typing unverified — reporting failure")
            lastDeliveryFailure = .deliveryUnverified
            return false
        }

        // Standard keyboard paste via Cmd+V. Once the events are posted,
        // trust that delivery succeeded — do NOT fall through to typeText,
        // which would cause double-paste in terminals and web apps where
        // AX verification reads the wrong element.
        let pasteboardWrite: PasteboardWrite
        switch preparePasteboardForPaste(text: pasteText, restoreClipboard: restoreClipboard) {
        case .prepared(let preparedWrite):
            pasteboardWrite = preparedWrite
        case .clipboardPreservationBlocked:
            debugLog("Existing clipboard cannot be snapshotted safely — falling back to Unicode typing")
            return await deliverViaDirectTypingFallback(
                text: Self.directTypingTextPreservingLinks(from: pasteText),
                bundleID: bundleID,
                windowTitle: windowTitle,
                browserURL: browserURL,
                targetApplication: targetApplication,
                baselineSnapshot: baselineSnapshot,
                requiresVerifiedDelivery: requiresVerifiedDelivery,
                preDispatchCheck: preDispatchSelectionCheck,
                interChunkFocusCheck: interChunkSelectionFocusCheck,
                noteDispatchWithoutReadback: { noteDispatchWithoutReadback() },
                pasteboardWriteToRestore: nil
            )
        case .writeFailed:
            lastDeliveryFailure = .writeFailed
            return false
        }

        guard !Task.isCancelled else {
            restoreClipboardIfNeeded(after: pasteboardWrite)
            return false
        }
        if await postPasteShortcutForCurrentDelivery(
            expectedTargetApplication: targetApplication,
            preDispatchCheck: preDispatchSelectionCheck
        ) {
            dispatchObserver?()
            guard let baselineSnapshot else {
                if requiresVerifiedDelivery {
                    debugLog("Cmd+V posted without verification baseline")
                    lastDeliveryFailure = .deliveryUnverified
                    restoreClipboardIfNeeded(after: pasteboardWrite)
                    return false
                }
                guard unverifiedDeliveryStayedOnTarget(targetApplication, bundleID: bundleID, method: "Cmd+V") else {
                    lastDeliveryFailure = .deliveryUnverified
                    restoreClipboardIfNeeded(after: pasteboardWrite)
                    return false
                }
                // A read-only snapshot can only upgrade the result: seeing the
                // text confirms the paste, while not seeing it changes nothing.
                if let advisoryBaselineSnapshot,
                   await readbackShowsLanding(
                       of: text,
                       baselineSnapshot: advisoryBaselineSnapshot,
                       bundleID: bundleID,
                       windowTitle: windowTitle,
                       browserURL: browserURL
                   ) {
                    debugLog("Cmd+V confirmed by read-only snapshot")
                    keyboardReadbackDuringDelivery = .landed
                    scheduleClipboardRestoreIfNeeded(after: pasteboardWrite)
                    return true
                }
                noteDispatchWithoutReadback(hadAdvisorySnapshot: advisoryBaselineSnapshot != nil)
                // The outer delivery transaction turns this into a recovery
                // copy held for the recovery window. Never restore an
                // unconfirmed paste on the short confirmed-paste timer.
                return true
            }

            let verified = await verifyDelivery(
                of: text,
                baselineSnapshot: baselineSnapshot,
                targetApplication: targetApplication,
                method: .pasteShortcut,
                requiresVerifiedDelivery: requiresVerifiedDelivery,
                bundleID: bundleID,
                windowTitle: windowTitle,
                browserURL: browserURL
            )
            if verified {
                scheduleClipboardRestoreIfNeeded(after: pasteboardWrite)
                return true
            }

            // Verification is advisory once Cmd+V has posted: Electron and
            // terminal AX trees often never reflect the pasted value, and
            // reporting failure here turns a delivered paste into a "Copied
            // to clipboard" notice and a double-paste hazard. Trust the
            // posted events while the target held the foreground; callers
            // that need proof (selection transforms) still get a failure.
            if !requiresVerifiedDelivery,
               unverifiedDeliveryStayedOnTarget(targetApplication, bundleID: bundleID, method: "Cmd+V") {
                debugLog("Cmd+V unverified but target held foreground — trusting posted paste")
                lastDeliveryUnconfirmedReason = lastDeliveryUnconfirmedReason ?? .readbackUnchanged
                return true
            }

            debugLog("Cmd+V unverified — restoring clipboard and reporting failure")
            lastDeliveryFailure = .deliveryUnverified
            restoreClipboardIfNeeded(after: pasteboardWrite)
            return false
        }

        // simulateCmdV failed — either no frontmost target or CGEvent
        // creation failed. Don't fall through to typing when there is
        // no target; restore the clipboard and report failure so the
        // caller can copy to clipboard as a fallback.
        if lastDeliveryFailure == .noFrontmostTarget
            || lastDeliveryFailure == .secureInputActive
            || lastDeliveryFailure == .targetActivationFailed
            || lastDeliveryFailure == .destinationChanged {
            debugLog("Cmd+V unavailable (\(String(describing: lastDeliveryFailure))) — skipping typing fallback")
            restoreClipboardIfNeeded(after: pasteboardWrite)
            return false
        }

        debugLog("Cmd+V failed to post — falling back to Unicode typing")
        return await deliverViaDirectTypingFallback(
            text: text,
            bundleID: bundleID,
            windowTitle: windowTitle,
            browserURL: browserURL,
            targetApplication: targetApplication,
            baselineSnapshot: baselineSnapshot,
            requiresVerifiedDelivery: requiresVerifiedDelivery,
            preDispatchCheck: preDispatchSelectionCheck,
            interChunkFocusCheck: interChunkSelectionFocusCheck,
            noteDispatchWithoutReadback: { noteDispatchWithoutReadback() },
            pasteboardWriteToRestore: pasteboardWrite
        )
    }

    @MainActor
    private func deliverViaDirectTypingFallback(
        text: String,
        bundleID: String?,
        windowTitle: String?,
        browserURL: String?,
        targetApplication: NSRunningApplication?,
        baselineSnapshot: TextInputSnapshot?,
        requiresVerifiedDelivery: Bool,
        preDispatchCheck: (() -> Bool)? = nil,
        interChunkFocusCheck: (@MainActor () -> Bool)? = nil,
        noteDispatchWithoutReadback: () -> Void,
        pasteboardWriteToRestore: PasteboardWrite?
    ) async -> Bool {
        let typed = await typeText(
            text,
            bundleID: bundleID,
            targetApplication: targetApplication,
            preDispatchCheck: preDispatchCheck,
            interChunkFocusCheck: interChunkFocusCheck
        )
        if let pasteboardWriteToRestore {
            restoreClipboardIfNeeded(after: pasteboardWriteToRestore)
        }
        guard typed else { return false }
        dispatchObserver?()
        guard let baselineSnapshot else {
            if requiresVerifiedDelivery {
                debugLog("Direct typing fallback posted without verification baseline")
                lastDeliveryFailure = .deliveryUnverified
                return false
            }
            guard unverifiedDeliveryStayedOnTarget(targetApplication, bundleID: bundleID, method: "Direct typing fallback") else {
                lastDeliveryFailure = .deliveryUnverified
                return false
            }
            noteDispatchWithoutReadback()
            return true
        }

        let verified = await verifyDelivery(
            of: text,
            baselineSnapshot: baselineSnapshot,
            targetApplication: targetApplication,
            method: .directTyping,
            requiresVerifiedDelivery: requiresVerifiedDelivery,
            bundleID: bundleID,
            windowTitle: windowTitle,
            browserURL: browserURL
        )
        if verified {
            return true
        }

        debugLog("Direct typing fallback unverified — reporting failure")
        lastDeliveryFailure = .deliveryUnverified
        return false
    }

    @MainActor
    private func verifyDelivery(
        of text: String,
        baselineSnapshot: TextInputSnapshot?,
        targetApplication: NSRunningApplication?,
        method: DeliveryMethod,
        requiresVerifiedDelivery: Bool,
        bundleID: String?,
        windowTitle: String?,
        browserURL: String?
    ) async -> Bool {
        guard let baselineSnapshot else {
            lastDeliveryUnconfirmedReason = .noReadableElement
            return true
        }

        // Every caller reaches verification only after an AX mutation or
        // keyboard event has committed. Run the settle delay/read in an
        // independently-owned task so cancellation cannot collapse the delay
        // and misclassify already-delivered text as unchanged.
        let verificationTask = Task { @MainActor in
            let expected = applyingInsertion(
                to: baselineSnapshot.value,
                selectedRange: baselineSnapshot.selectedRange,
                insertedText: text
            )
            // Built once: every readback below compares against the same
            // baseline, which is normalized at most once (APPLE-IOS-ZW).
            let expectation = DeliveryEvidence.Expectation(
                baseline: baselineSnapshot.value,
                expected: expected.text,
                inserted: text
            )
            let evidence: (TextInputSnapshot) -> DeliveryEvidence = { current in
                expectation.classify(current.value)
            }
            // Only positive evidence may finish early. An unchanged/unreadable
            // field is not evidence of failure until its settle budget expires.
            let verified = await DeliveryReadiness.wait(
                timeout: verificationDelay(for: method)
            ) {
                self.textSnapshot(
                    for: baselineSnapshot.element,
                    bundleID: bundleID,
                    windowTitle: windowTitle,
                    browserURL: browserURL
                ).map(evidence) == .landed
            }
            let afterKeyboardInput = method != .accessibility
            if verified {
                keyboardReadbackDuringDelivery = Self.keyboardReadback(
                    from: .landed, afterKeyboardInput: afterKeyboardInput
                )
                return true
            }

            let currentSnapshot = textSnapshot(
                for: baselineSnapshot.element,
                bundleID: bundleID,
                windowTitle: windowTitle,
                browserURL: browserURL
            )

            guard let currentSnapshot else {
                // Element became unreadable — delivery likely succeeded but the app
                // changed state (e.g. focus shifted, terminal scrolled). Returning false
                // here would trigger a second delivery attempt, causing double-paste.
                if requiresVerifiedDelivery {
                    debugLog("Verification: element unreadable after \(method) — reporting failure")
                    return false
                }
                lastDeliveryUnconfirmedReason = .readbackUnreadable
                debugLog("Verification: element unreadable after \(method) — assuming success")
                return true
            }

            let finalEvidence = evidence(currentSnapshot)
            keyboardReadbackDuringDelivery = Self.keyboardReadback(
                from: finalEvidence, afterKeyboardInput: afterKeyboardInput
            )
            switch finalEvidence {
            case .landed:
                return true
            case .unchanged:
                // Only report failure when the value is completely unchanged
                // from baseline — that is the one signal that delivery
                // genuinely did not reach the target element (e.g. the app
                // intercepts Cmd+V for something else).
                debugLog("Verification: value unchanged after \(method) — delivery may have failed")
                return false
            case .changedWithoutText:
                // The app likely accepted the text and transformed it beyond
                // recognition. Treat as success to avoid double-paste.
                lastDeliveryUnconfirmedReason = .readbackChangedWithoutText
                debugLog("Verification: value changed after \(method) without the dictated text — assuming success")
                return true
            }
        }
        return await verificationTask.value
    }

    /// Side-effect-free readback for targets whose snapshot is trusted to
    /// confirm a paste but not to fail one.
    @MainActor
    private func readbackShowsLanding(
        of text: String,
        baselineSnapshot: TextInputSnapshot,
        bundleID: String?,
        windowTitle: String?,
        browserURL: String?
    ) async -> Bool {
        let expected = applyingInsertion(
            to: baselineSnapshot.value,
            selectedRange: baselineSnapshot.selectedRange,
            insertedText: text
        )
        return await DeliveryReadiness.wait(timeout: verificationDelay(for: .pasteShortcut)) {
            guard let current = self.textSnapshot(
                for: baselineSnapshot.element,
                bundleID: bundleID,
                windowTitle: windowTitle,
                browserURL: browserURL
            ) else { return false }
            return DeliveryEvidence.classify(
                baseline: baselineSnapshot.value,
                expected: expected.text,
                current: current.value,
                inserted: text
            ) == .landed
        }
    }

    /// Reads only the element retained by a delivery receipt. Deliberately does
    /// not fall back to whichever field is currently focused: learning from a
    /// different field would turn unrelated user edits into dictation feedback.
    /// Target identity and sensitivity are recomputed on every read rather than
    /// trusting delivery-time state for the entire observation window.
    @MainActor
    func exactReceiptSnapshot(
        for receipt: DeliveryReceipt
    ) -> CorrectionReceiptSnapshot? {
        guard let runningApplication = NSRunningApplication(
            processIdentifier: receipt.targetProcessIdentifier
        ) else {
            return nil
        }
        applyMessagingTimeout(to: receipt.element)
        guard let snapshot = textSnapshot(
            for: receipt.element,
            bundleID: runningApplication.bundleIdentifier,
            windowTitle: receipt.windowTitle,
            browserURL: receipt.browserURL
        ) else {
            return nil
        }

        return CorrectionReceiptSnapshot(
            fullFieldContent: snapshot.value,
            processIdentifier: runningApplication.processIdentifier,
            bundleIdentifier: runningApplication.bundleIdentifier,
            isSensitiveInput: snapshot.targetFingerprint?.isSensitiveInput,
            targetFingerprint: snapshot.targetFingerprint,
            elementIdentity: snapshot.elementIdentity
        )
    }

    private func captureDeliveryEvidence(
        baselineSnapshot: TextInputSnapshot?,
        targetApplication: NSRunningApplication?,
        bundleID: String?,
        windowTitle: String?,
        browserURL: String?,
        retainReceipt: Bool
    ) -> CapturedDeliveryEvidence? {
        guard let baselineSnapshot,
              let targetApplication,
              let postDeliverySnapshot = textSnapshot(
                for: baselineSnapshot.element,
                bundleID: bundleID,
                windowTitle: windowTitle,
                browserURL: browserURL
              )
        else {
            return nil
        }

        let elementIdentity: CorrectionElementIdentity?
        switch CorrectionElementIdentity.deliveryEvidence(
            baseline: baselineSnapshot.elementIdentity,
            settled: postDeliverySnapshot.elementIdentity
        ) {
        case .exact(let identity):
            elementIdentity = identity
        case .metadataOnly:
            elementIdentity = nil
        case .conflicting:
            // A known window transition invalidates the insertion evidence.
            return nil
        }

        // A correction-only snapshot is not delivery verification. If the
        // retained element is unchanged, Cmd+V may have been intercepted and
        // its old selected text must not become false acceptance evidence.
        guard Self.shouldIssueCorrectionReceipt(
            baselineValue: baselineSnapshot.value,
            postDeliveryValue: postDeliverySnapshot.value
        ) else {
            return nil
        }

        let selectedRange = baselineSnapshot.selectedRange.map {
            SelectionRange(location: $0.location, length: $0.length)
        }
        guard let anchoredInsertion = Self.makeUTF16InsertionAnchor(
            baselineValue: baselineSnapshot.value,
            selectedRange: selectedRange,
            postDeliveryValue: postDeliverySnapshot.value
        ), !anchoredInsertion.targetObservedInsertedText.isEmpty else {
            return nil
        }

        let attribution = Self.makeDeliveryAttribution(
            targetProcessIdentifier: targetApplication.processIdentifier,
            targetBundleIdentifier: targetApplication.bundleIdentifier,
            targetFingerprint: baselineSnapshot.targetFingerprint,
            anchor: anchoredInsertion.anchor,
            preDeliveryFieldUTF16Length: (baselineSnapshot.value as NSString).length,
            elementIdentity: elementIdentity
        )
        let receipt = retainReceipt ? DeliveryReceipt(
            targetProcessIdentifier: targetApplication.processIdentifier,
            targetBundleIdentifier: targetApplication.bundleIdentifier,
            targetObservedInsertedText: anchoredInsertion.targetObservedInsertedText,
            anchor: anchoredInsertion.anchor,
            element: baselineSnapshot.element,
            windowTitle: windowTitle,
            browserURL: browserURL,
            elementIdentity: elementIdentity
        ) : nil

        return CapturedDeliveryEvidence(
            receipt: receipt,
            attribution: attribution,
            targetObservedSettledText: anchoredInsertion.targetObservedInsertedText
        )
    }

    /// Builds the text-free attribution value shared by receipt and no-receipt
    /// correction paths. Invalid or unidentified targets fail closed.
    static func makeDeliveryAttribution(
        targetProcessIdentifier: pid_t?,
        targetBundleIdentifier: String?,
        targetFingerprint: ContextTargetFingerprint?,
        anchor: UTF16InsertionAnchor,
        preDeliveryFieldUTF16Length: Int,
        elementIdentity: CorrectionElementIdentity? = nil
    ) -> DeliveryAttribution? {
        guard let targetProcessIdentifier,
              let targetBundleIdentifier,
              !targetBundleIdentifier.isEmpty,
              preDeliveryFieldUTF16Length >= 0,
              anchor.replacedRange.location >= 0,
              anchor.replacedRange.length >= 0,
              anchor.replacedRange.location + anchor.replacedRange.length
                <= preDeliveryFieldUTF16Length else {
            return nil
        }

        return DeliveryAttribution(
            targetProcessIdentifier: targetProcessIdentifier,
            targetBundleIdentifier: targetBundleIdentifier,
            isSensitiveInput: targetFingerprint?.isSensitiveInput,
            targetFingerprint: targetFingerprint,
            anchor: anchor,
            preDeliveryFieldUTF16Length: preDeliveryFieldUTF16Length,
            wholeFieldOwned: anchor.replacedRange.location == 0
                && anchor.replacedRange.length == preDeliveryFieldUTF16Length,
            elementIdentity: elementIdentity
        )
    }

    /// Builds an AX-compatible anchor using only strings and UTF-16 ranges.
    /// Returning nil means the target's post-delivery value could not be
    /// explained as one replacement inside the baseline value.
    static func makeUTF16InsertionAnchor(
        baselineValue: String,
        selectedRange: SelectionRange?,
        postDeliveryValue: String
    ) -> (anchor: UTF16InsertionAnchor, targetObservedInsertedText: String)? {
        let baseline = baselineValue as NSString
        let requestedLocation = selectedRange?.location ?? baseline.length
        let location = max(0, min(requestedLocation, baseline.length))
        let requestedLength = selectedRange?.length ?? 0
        let length = max(0, min(requestedLength, baseline.length - location))
        let replacedRange = SelectionRange(location: location, length: length)
        let anchor = UTF16InsertionAnchor(
            replacedRange: replacedRange,
            prefix: baseline.substring(to: location),
            suffix: baseline.substring(from: location + length)
        )

        guard let targetObservedInsertedText = anchoredInsertedRegion(
            in: postDeliveryValue,
            anchor: anchor
        ) else {
            return nil
        }
        return (anchor, targetObservedInsertedText)
    }

    /// Extracts the region between an anchor's exact UTF-16 prefix and suffix.
    /// This function intentionally performs no fuzzy matching.
    static func anchoredInsertedRegion(
        in fieldValue: String,
        anchor: UTF16InsertionAnchor
    ) -> String? {
        let field = fieldValue as NSString
        let prefixLength = anchor.prefixUTF16Length
        let suffixLength = anchor.suffixUTF16Length
        guard field.length >= prefixLength + suffixLength else {
            return nil
        }
        let prefix = field.substring(to: prefixLength)
        let suffix = field.substring(from: field.length - suffixLength)
        guard anchor.matches(prefix: prefix, suffix: suffix) else {
            return nil
        }

        return field.substring(
            with: NSRange(
                location: prefixLength,
                length: field.length - prefixLength - suffixLength
            )
        )
    }

    @MainActor
    func discoverInsertionCandidateElementsForTesting(
        startingAt focusedElement: AXUIElement,
        messagingTimeout: Float? = nil
    ) -> [AXUIElement] {
        insertionCandidates(startingAt: focusedElement, messagingTimeout: messagingTimeout).map(\.element)
    }

    private func insertionCandidates(
        startingAt focusedElement: AXUIElement,
        messagingTimeout: Float? = nil,
        deadline: ContinuousClock.Instant = ContinuousClock.now + PasteManager.accessibilityTreeWalkBudget
    ) -> [TextInputCandidate] {
        var candidates: [TextInputCandidate] = []
        var visited = Set<CFHashCode>()
        let effectiveTimeout = messagingTimeout ?? PasteManager.accessibilityMessagingTimeout
        applyMessagingTimeout(messagingTimeout, to: focusedElement)

        func append(_ element: AXUIElement, relation: CandidateRelation) {
            guard ContinuousClock.now < deadline else { return }
            let hash = CFHash(element)
            guard !visited.contains(hash) else { return }
            visited.insert(hash)
            applyMessagingTimeout(messagingTimeout, to: element)
            guard let candidate = makeTextInputCandidate(
                element,
                relation: relation,
                messagingTimeout: messagingTimeout,
                deadline: deadline
            ) else {
                return
            }
            candidates.append(candidate)
        }

        append(focusedElement, relation: .focused)
        appendDescendantCandidates(
            of: focusedElement,
            depth: 1,
            maxDepth: 3,
            messagingTimeout: messagingTimeout,
            deadline: deadline,
            into: &candidates,
            visited: &visited
        )

        var ancestor: AXUIElement? = focusedElement
        for depth in 1...4 {
            guard ContinuousClock.now < deadline,
                  let current = ancestor,
                  let parent = copyElementAttribute(current, kAXParentAttribute as CFString, timeout: effectiveTimeout) else {
                break
            }
            applyMessagingTimeout(messagingTimeout, to: parent)
            append(parent, relation: .ancestor(depth: depth))
            ancestor = parent
        }

        let sorted = candidates.sorted { left, right in
            if left.score == right.score {
                return describe(left) < describe(right)
            }
            return left.score > right.score
        }

        debugLog("AX insertion candidates: \(sorted.map(describe).joined(separator: " | "))")
        return sorted
    }

    /// One walk of the focused element's neighbourhood. Every candidate
    /// carries the value it had at walk time, so reuse it only while no
    /// suspension point or write of ours has intervened.
    private struct FocusedInputCandidates {
        let focusedElement: AXUIElement
        let candidates: [TextInputCandidate]
    }

    private func focusedInputCandidates(
        for targetApplication: NSRunningApplication?,
        messagingTimeout: Float? = nil
    ) -> FocusedInputCandidates? {
        guard let targetApplication else { return nil }

        let effectiveTimeout = messagingTimeout ?? PasteManager.accessibilityMessagingTimeout
        let axApp = makeApplicationAXElement(for: targetApplication.processIdentifier, timeout: effectiveTimeout)
        guard let focusedElement = copyElementAttribute(
            axApp,
            kAXFocusedUIElementAttribute as CFString,
            timeout: effectiveTimeout
        ) else {
            return nil
        }
        applyMessagingTimeout(messagingTimeout, to: focusedElement)
        return FocusedInputCandidates(
            focusedElement: focusedElement,
            candidates: insertionCandidates(startingAt: focusedElement, messagingTimeout: messagingTimeout)
        )
    }

    private func focusedTextSnapshot(
        candidates focusedCandidates: FocusedInputCandidates?,
        bundleID: String?,
        windowTitle: String?,
        browserURL: String?
    ) -> TextInputSnapshot? {
        guard let focusedCandidates else { return nil }

        for candidate in focusedCandidates.candidates {
            if let snapshot = textSnapshot(
                for: candidate,
                bundleID: bundleID,
                windowTitle: windowTitle,
                browserURL: browserURL,
                allowReadOnly: true
            ) {
                return snapshot
            }
        }

        return nil
    }

    private func textSnapshot(
        for candidate: TextInputCandidate,
        bundleID: String? = nil,
        windowTitle: String? = nil,
        browserURL: String? = nil,
        allowReadOnly: Bool = false
    ) -> TextInputSnapshot? {
        guard candidate.hasReliableValue else { return nil }
        guard allowReadOnly || candidate.supportsAXValueInsertion else { return nil }

        let sanitizedValue = AccessibilityPlaceholderFilter.sanitizeFocusedFieldValue(
            candidate.value,
            bundleID: bundleID,
            windowTitle: windowTitle,
            browserURL: browserURL,
            placeholderValue: candidate.placeholderValue
        )
        let baselineValue = sanitizedValue.isEmpty ? "" : sanitizedValue
        let selectedRange = baselineValue.isEmpty ? nil : candidate.selectedRange

        return TextInputSnapshot(
            element: candidate.element,
            value: baselineValue,
            selectedRange: selectedRange,
            targetFingerprint: targetFingerprint(
                for: candidate.element,
                selectedRange: selectedRange
            ),
            elementIdentity: CorrectionElementIdentity.capture(for: candidate.element)
        )
    }

    private func textSnapshot(
        for element: AXUIElement,
        bundleID: String? = nil,
        windowTitle: String? = nil,
        browserURL: String? = nil
    ) -> TextInputSnapshot? {
        guard let candidate = makeTextInputCandidate(element, relation: .focused) else {
            return nil
        }
        return textSnapshot(
            for: candidate,
            bundleID: bundleID,
            windowTitle: windowTitle,
            browserURL: browserURL,
            allowReadOnly: true
        )
    }

    /// Mirrors ContextExtractor's tokenization and bucketing so delivery-time
    /// evidence can be compared with a later hot snapshot without retaining AX
    /// labels or other raw target text.
    private func targetFingerprint(
        for element: AXUIElement,
        selectedRange: CFRange?
    ) -> ContextTargetFingerprint? {
        let role = copyStringAttribute(element, kAXRoleAttribute as CFString)
        let subrole = copyStringAttribute(element, kAXSubroleAttribute as CFString)
        guard role != nil || subrole != nil else { return nil }

        return ContextTargetFingerprint(
            role: role,
            subrole: subrole,
            isSensitiveInput: Self.isSensitiveTextInput(role: role, subrole: subrole),
            identifierToken: Self.stableTargetToken(
                copyStringAttribute(element, kAXIdentifierAttribute as CFString)
            ),
            titleToken: Self.stableTargetToken(
                copyStringAttribute(element, kAXTitleAttribute as CFString)
            ),
            descriptionToken: Self.stableTargetToken(
                copyStringAttribute(element, kAXDescriptionAttribute as CFString)
            ),
            placeholderToken: Self.stableTargetToken(
                copyStringAttribute(element, kAXPlaceholderValueAttribute as CFString)
            ),
            helpToken: Self.stableTargetToken(
                copyStringAttribute(element, kAXHelpAttribute as CFString)
            ),
            frameBucket: targetFrameBucket(for: element),
            selectedRangeBucket: selectedRange.map(Self.selectedRangeBucket)
        )
    }

    private static func isSensitiveTextInput(role: String?, subrole: String?) -> Bool {
        [role, subrole]
            .compactMap { $0?.lowercased() }
            .contains { $0.contains("secure") && $0.contains("text") }
    }

    private func targetFrameBucket(for element: AXUIElement) -> String? {
        guard let position = AXGeometry.point(element, kAXPositionAttribute as CFString),
              let size = AXGeometry.size(element, kAXSizeAttribute as CFString) else {
            return nil
        }
        return AXGeometry.frameBucket(position: position, size: size)
    }

    private static func selectedRangeBucket(_ range: CFRange) -> String {
        let location = max(0, range.location / 80)
        let length = max(0, range.length / 20)
        return "\(location):\(length)"
    }

    private static func stableTargetToken(_ value: String?) -> String? {
        guard let value else { return nil }
        let normalized = value
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .lowercased()
        guard !normalized.isEmpty else { return nil }
        return String(fnv1a64(normalized), radix: 16)
    }

    private static func fnv1a64(_ value: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }

    private func appendDescendantCandidates(
        of element: AXUIElement,
        depth: Int,
        maxDepth: Int,
        messagingTimeout: Float? = nil,
        deadline: ContinuousClock.Instant,
        into candidates: inout [TextInputCandidate],
        visited: inout Set<CFHashCode>
    ) {
        guard depth <= maxDepth, ContinuousClock.now < deadline else { return }
        let effectiveTimeout = messagingTimeout ?? PasteManager.accessibilityMessagingTimeout
        for child in copyElementArrayAttribute(
            element,
            kAXChildrenAttribute as CFString,
            timeout: effectiveTimeout,
            maxCount: 24
        ) {
            guard ContinuousClock.now < deadline else { break }
            let hash = CFHash(child)
            guard !visited.contains(hash) else { continue }
            visited.insert(hash)
            applyMessagingTimeout(messagingTimeout, to: child)
            if let candidate = makeTextInputCandidate(
                child,
                relation: .descendant(depth: depth),
                messagingTimeout: messagingTimeout,
                deadline: deadline
            ) {
                candidates.append(candidate)
            }
            appendDescendantCandidates(
                of: child,
                depth: depth + 1,
                maxDepth: maxDepth,
                messagingTimeout: messagingTimeout,
                deadline: deadline,
                into: &candidates,
                visited: &visited
            )
        }
    }

    private func makeTextInputCandidate(
        _ element: AXUIElement,
        relation: CandidateRelation,
        messagingTimeout: Float? = nil,
        deadline: ContinuousClock.Instant? = nil
    ) -> TextInputCandidate? {
        func withinBudget() -> Bool {
            deadline.map { ContinuousClock.now < $0 } ?? true
        }

        guard withinBudget() else { return nil }
        applyMessagingTimeout(messagingTimeout, to: element)
        let role = copyStringAttribute(element, kAXRoleAttribute as CFString)
        guard withinBudget() else { return nil }
        let subrole = copyStringAttribute(element, kAXSubroleAttribute as CFString)
        guard isDirectTextInputRole(role: role, subrole: subrole) else {
            return nil
        }

        guard withinBudget() else { return nil }
        let valueRead = copyValueAttributeWithStatus(element)
        guard withinBudget() else { return nil }
        let placeholderValue = copyStringAttribute(element, kAXPlaceholderValueAttribute as CFString)
        guard withinBudget() else { return nil }
        let selectedRange = copySelectedRangeAttribute(element)
        guard withinBudget() else { return nil }
        let isValueSettable = isAttributeSettable(
            element,
            attribute: kAXValueAttribute as CFString
        )

        return TextInputCandidate(
            element: element,
            relation: relation,
            role: role,
            subrole: subrole,
            value: valueRead.value ?? "",
            hasReliableValue: valueRead.isReliable,
            placeholderValue: placeholderValue,
            selectedRange: selectedRange,
            isValueSettable: isValueSettable
        )
    }

    private func makeApplicationAXElement(
        for processIdentifier: pid_t,
        timeout: Float = PasteManager.accessibilityMessagingTimeout
    ) -> AXUIElement {
        let element = AXUIElementCreateApplication(processIdentifier)
        applyMessagingTimeout(to: element, timeout: timeout)
        return element
    }

    private func applyMessagingTimeout(
        to element: AXUIElement,
        timeout: Float = PasteManager.accessibilityMessagingTimeout
    ) {
        if let hooks = accessibilityDiscoveryHooks {
            hooks.setTimeout(element, timeout)
            return
        }
        AXUIElementSetMessagingTimeout(element, timeout)
    }

    private func applyMessagingTimeout(_ timeout: Float?, to element: AXUIElement) {
        guard let timeout else { return }
        applyMessagingTimeout(to: element, timeout: timeout)
    }

    private func copyElementAttribute(
        _ element: AXUIElement,
        _ attribute: CFString,
        timeout: Float = PasteManager.accessibilityMessagingTimeout
    ) -> AXUIElement? {
        if let hooks = accessibilityDiscoveryHooks {
            guard let child = hooks.copyElement(element, attribute as String) else {
                return nil
            }
            applyMessagingTimeout(to: child, timeout: timeout)
            return child
        }
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success,
              let value else {
            return nil
        }
        guard CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        let child = (value as! AXUIElement)
        applyMessagingTimeout(to: child, timeout: timeout)
        return child
    }

    private func copyElementArrayAttribute(
        _ element: AXUIElement,
        _ attribute: CFString,
        timeout: Float = PasteManager.accessibilityMessagingTimeout,
        maxCount: Int
    ) -> [AXUIElement] {
        guard maxCount > 0 else { return [] }
        if let hooks = accessibilityDiscoveryHooks {
            let children = Array(hooks.copyElementArray(element, attribute as String).prefix(maxCount))
            for child in children {
                applyMessagingTimeout(to: child, timeout: timeout)
            }
            return children
        }
        var cfValues: CFArray?
        let status = AXUIElementCopyAttributeValues(
            element,
            attribute,
            0,
            CFIndex(maxCount),
            &cfValues
        )
        guard status == .success, let cfValues else {
            return []
        }
        let count = min(CFArrayGetCount(cfValues), maxCount)
        var elements: [AXUIElement] = []
        elements.reserveCapacity(count)
        for index in 0..<count {
            guard let rawPtr = CFArrayGetValueAtIndex(cfValues, index) else { continue }
            let cfObject = Unmanaged<CFTypeRef>.fromOpaque(rawPtr).takeUnretainedValue()
            guard CFGetTypeID(cfObject) == AXUIElementGetTypeID() else { continue }
            let child = unsafeBitCast(cfObject, to: AXUIElement.self)
            applyMessagingTimeout(to: child, timeout: timeout)
            elements.append(child)
        }
        return elements
    }

    private func copyStringAttribute(_ element: AXUIElement, _ attribute: CFString) -> String? {
        if let hooks = accessibilityDiscoveryHooks {
            return hooks.copyString(element, attribute as String)
        }
        var value: AnyObject?
        guard AXUIElementCopyAttributeValue(element, attribute, &value) == .success else {
            return nil
        }
        return value as? String
    }

    private func copyValueAttributeWithStatus(_ element: AXUIElement) -> (value: String?, isReliable: Bool) {
        if let hooks = accessibilityDiscoveryHooks {
            return (hooks.copyString(element, kAXValueAttribute as String) ?? "", true)
        }
        var value: AnyObject?
        let status = AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &value)
        switch status {
        case .success:
            if let stringValue = value as? String {
                return (stringValue, true)
            }
            if value == nil || value is NSNull {
                return ("", true)
            }
            return (nil, false)
        case .noValue:
            return ("", true)
        default:
            return (nil, false)
        }
    }

    private func isAttributeSettable(_ element: AXUIElement, attribute: CFString) -> Bool {
        if let accessibilityWriteHooks {
            return accessibilityWriteHooks.isSettable(element, attribute as String)
        }
        if let hooks = accessibilityDiscoveryHooks {
            return hooks.isSettable(element, attribute as String)
        }
        var isSettable = DarwinBoolean(false)
        guard AXUIElementIsAttributeSettable(element, attribute, &isSettable) == .success else {
            return false
        }
        return isSettable.boolValue
    }

    private func copySelectedRangeAttribute(_ element: AXUIElement) -> CFRange? {
        if let hooks = accessibilityDiscoveryHooks {
            return hooks.copySelectedRange(element)
        }
        var selectedRangeRef: AnyObject?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &selectedRangeRef) == .success,
              let selectedRangeRef else {
            return nil
        }

        guard CFGetTypeID(selectedRangeRef) == AXValueGetTypeID() else { return nil }
        let axValue = selectedRangeRef as! AXValue
        guard AXValueGetType(axValue) == .cfRange else {
            return nil
        }

        var selectedRange = CFRange()
        guard AXValueGetValue(axValue, .cfRange, &selectedRange) else {
            return nil
        }

        return selectedRange
    }

    // MARK: - Smart spacing

    /// Adjusts text for seamless consecutive pastes by reading the surrounding
    /// cursor context via AX:
    ///   - Prepends a space when the immediate preceding char is not whitespace
    ///   - Lowercases the first letter when continuing after prior prose,
    ///     even if the cursor sits after trailing spaces
    ///   - Capitalizes the first letter after a sentence boundary
    ///   - After a bare word, lowercases clear continuations ("and", "but")
    ///     or restores ". " when our last delivery was a finished sentence
    ///     whose period was left off
    ///
    /// Only applies the space/lowercase adjustments when we can verify that
    /// the text before the cursor ends with our own most recent insertion.
    /// Rich text editors (e.g. browser contenteditables) expose AX content
    /// whose cursor/ordering doesn't reliably reflect the caret, so trusting
    /// it causes false positives. Capitalization at field start is safe and
    /// always applies.
    func applySmartSpacing(
        to text: String,
        for targetApplication: NSRunningApplication?,
        bundleID: String?,
        windowTitle: String?,
        browserURL: String?
    ) -> String {
        let textBeforeCursor = textBeforeCursor(
            for: targetApplication,
            bundleID: bundleID,
            windowTitle: windowTitle,
            browserURL: browserURL
        )
        let target = SmartInsertionSpacing.Target(
            bundleID: bundleID,
            windowTitle: windowTitle,
            browserURL: browserURL
        )
        let context = SmartInsertionSpacing.cursorContext(
            textBeforeCursor: textBeforeCursor,
            lastDelivery: lastInsertion,
            target: target,
            autoPunctuationEnabled: Defaults[.autoPunctuationEnabled]
        )

        return SmartInsertionSpacing.adjustedText(
            text,
            context: context
        )
    }

    static func adjustTextForInsertionContext(
        _ text: String,
        textBeforeCursor: String?,
        continuesFromOurInsertion: Bool
    ) -> String {
        SmartInsertionSpacing.adjustedText(
            text,
            context: SmartInsertionSpacing.CursorContext(
                textBeforeCursor: textBeforeCursor,
                continuesFromLastDelivery: continuesFromOurInsertion
            )
        )
    }

    /// Reads the text before the cursor in the focused text field of the target
    /// app. Returns nil if the field is empty or unreadable.
    private func textBeforeCursor(
        for targetApplication: NSRunningApplication?,
        bundleID: String?,
        windowTitle: String?,
        browserURL: String?
    ) -> String? {
        guard let targetApplication else { return nil }
        let axApp = makeApplicationAXElement(for: targetApplication.processIdentifier)
        guard let focused = copyElementAttribute(axApp, kAXFocusedUIElementAttribute as CFString) else {
            return nil
        }

        guard let value = copyStringAttribute(focused, kAXValueAttribute as CFString),
              !value.isEmpty else {
            return nil
        }

        let sanitizedValue = AccessibilityPlaceholderFilter.sanitizeFocusedFieldValue(
            value,
            bundleID: bundleID ?? targetApplication.bundleIdentifier,
            windowTitle: windowTitle,
            browserURL: browserURL,
            placeholderValue: copyStringAttribute(focused, kAXPlaceholderValueAttribute as CFString)
        )
        guard !sanitizedValue.isEmpty else { return nil }

        if let selectedRange = copySelectedRangeAttribute(focused) {
            let cursorPos = selectedRange.location
            guard cursorPos >= 0 else { return nil }

            let nsValue = sanitizedValue as NSString
            let clampedCursorPos = max(0, min(cursorPos, nsValue.length))
            return nsValue.substring(to: clampedCursorPos)
        }

        return sanitizedValue
    }

    private func applyingInsertion(to currentValue: String, selectedRange: CFRange?, insertedText: String) -> (text: String, cursorLocation: Int) {
        guard let selectedRange else {
            let updated = currentValue.isEmpty ? insertedText : currentValue + insertedText
            return (updated, updated.utf16.count)
        }

        let nsValue = currentValue as NSString
        let location = max(0, min(selectedRange.location, nsValue.length))
        let length = max(0, min(selectedRange.length, nsValue.length - location))
        let range = NSRange(location: location, length: length)
        return (
            nsValue.replacingCharacters(in: range, with: insertedText),
            location + insertedText.utf16.count
        )
    }

    private func typingChunkSize(for bundleID: String?) -> Int {
        switch bundleID {
        case "com.openai.codex":
            return 8
        default:
            return 20
        }
    }

    private func typingInterChunkDelay(for bundleID: String?) -> Duration {
        switch bundleID {
        case "com.openai.codex":
            return .milliseconds(12)
        default:
            return .milliseconds(5)
        }
    }

    @MainActor
    private func verificationDelay(for method: DeliveryMethod) -> Duration {
        let baseMilliseconds = Self.baseVerificationDelayMilliseconds(for: method)
        let variant = PerformanceExperiments.shared.assignment(
            for: .pasteVerificationDelay,
            source: "paste_delivery"
        ).variant
        return .milliseconds(Self.adjustedVerificationDelayMilliseconds(
            baseMilliseconds: baseMilliseconds,
            variant: variant
        ))
    }

    /// Upper bound on waiting for readback evidence; a landed paste returns as
    /// soon as it reads back. Chromium and WebKit publish AX value changes
    /// asynchronously, often 100–250 ms after the keystroke, and a budget
    /// shorter than that reports landed pastes as unconfirmed.
    private static func baseVerificationDelayMilliseconds(for method: DeliveryMethod) -> Int {
        switch method {
        case .accessibility:
            // Kept short: an ignored AX write falls through to Cmd+V, so this
            // budget is paid before the user sees anything.
            return 100
        case .directTyping:
            return 250
        case .pasteShortcut:
            return 350
        }
    }

    nonisolated static func adjustedVerificationDelayMilliseconds(
        baseMilliseconds: Int,
        variant: String
    ) -> Int {
        switch variant {
        case "short", "short_80ms":
            return min(baseMilliseconds, 80)
        case "short_60ms":
            return min(baseMilliseconds, 60)
        case "aggressive", "aggressive_40ms":
            return min(baseMilliseconds, 40)
        case "no_wait", "zero":
            return 0
        default:
            return baseMilliseconds
        }
    }

    private func selectionCopyDelay(for targetProfile: TextInputTargetProfile) -> Duration {
        switch targetProfile.kind {
        case .codexApp, .cmuxApp, .grokBotApp:
            return .milliseconds(180)
        case .claudeWeb, .discordDesktop, .discordWeb, .linkedInWeb, .grokWeb, .t3Web:
            return .milliseconds(140)
        case .terminalApp, .electronEditorApp, .firefoxEngineBrowser, .microsoftOfficeApp, .googleDocsWeb, .gmailWeb, .protonMailWeb, .webMailClient, .unknown:
            return .milliseconds(90)
        }
    }

    private func sendDelay(for targetProfile: TextInputTargetProfile) -> Duration {
        targetProfile.autoSendDelay
    }

    private func describe(_ candidate: TextInputCandidate) -> String {
        let relation: String = {
            switch candidate.relation {
            case .focused:
                return "focused"
            case .descendant(let depth):
                return "descendant:\(depth)"
            case .ancestor(let depth):
                return "ancestor:\(depth)"
            }
        }()
        let hasTitle = !(copyStringAttribute(candidate.element, kAXTitleAttribute as CFString) ?? "").isEmpty
        let hasPlaceholder = !(candidate.placeholderValue ?? "").isEmpty
        return "score=\(candidate.score),relation=\(relation),role=\(candidate.role ?? "?"),subrole=\(candidate.subrole ?? "-"),hasTitle=\(hasTitle),hasPlaceholder=\(hasPlaceholder)"
    }

    private func describe(_ selectedRange: SelectionRange?) -> String {
        guard let selectedRange else { return "nil" }
        return "loc=\(selectedRange.location),len=\(selectedRange.length)"
    }

    private func debugLog(_ message: String) {
        // Unified log so paste failures stay diagnosable in release builds
        // (`log show --predicate 'subsystem == "com.resonance.resonant"'`).
        Self.log.notice("\(message, privacy: .public)")
#if DEBUG
        print("[PasteManager] \(message)")
#endif
    }

    private func resolveTargetApplication(preferred: NSRunningApplication?) -> NSRunningApplication? {
        if let frontmost = frontmostApplication() {
            return frontmost
        }

        guard let preferred,
              !preferred.isTerminated else {
            return nil
        }

        return preferred
    }

    /// Capture at speech stop, not at speech start. AX handles identify the
    /// destination without retaining the user's surrounding text.
    struct DeliveryTarget {
        let application: NSRunningApplication?
        let window: AXUIElement?
        let field: AXUIElement?
        let focus: DeliveryRecoveryPolicy.Focus
        let windowTitle: String?
        let browserURL: String?
        let selectionMarkerRange: AnyObject?

        init(
            application: NSRunningApplication?,
            window: AXUIElement?,
            field: AXUIElement?,
            focus: DeliveryRecoveryPolicy.Focus,
            windowTitle: String?,
            browserURL: String?,
            selectionMarkerRange: AnyObject? = nil
        ) {
            self.application = application
            self.window = window
            self.field = field
            self.focus = focus
            self.windowTitle = windowTitle
            self.browserURL = browserURL
            self.selectionMarkerRange = selectionMarkerRange
        }

        /// Context extracted when recording began is reusable only while the
        /// destination still identifies the same surface.
        func matches(_ other: DeliveryTarget) -> Bool {
            guard application?.processIdentifier == other.application?.processIdentifier,
                  windowTitle == other.windowTitle, browserURL == other.browserURL else { return false }
            func equal(_ lhs: AXUIElement?, _ rhs: AXUIElement?) -> Bool {
                switch (lhs, rhs) {
                case let (lhs?, rhs?): return CFEqual(lhs, rhs)
                case (nil, nil): return true
                default: return false
                }
            }
            return equal(window, other.window) && equal(field, other.field)
        }
    }

    @MainActor
    func captureDeliveryTarget() -> DeliveryTarget {
        let app = frontmostApplication()
        guard let app else {
            return DeliveryTarget(application: nil, window: nil, field: nil, focus: .unknown, windowTitle: nil, browserURL: nil)
        }
        let axApp = makeApplicationAXElement(
            for: app.processIdentifier,
            timeout: Self.deliveryTargetMessagingTimeout
        )
        let window = copyElementAttribute(
            axApp,
            kAXFocusedWindowAttribute as CFString,
            timeout: Self.deliveryTargetMessagingTimeout
        )
        let field = copyElementAttribute(
            axApp,
            kAXFocusedUIElementAttribute as CFString,
            timeout: Self.deliveryTargetMessagingTimeout
        )
        let title = window.flatMap { copyStringAttribute($0, kAXTitleAttribute as CFString) }
        let document = window.flatMap { copyStringAttribute($0, kAXDocumentAttribute as CFString) }
        let profile = TextInputTargetProfile(bundleID: app.bundleIdentifier, windowTitle: title, browserURL: document, bundleURL: app.bundleURL)
        let focus = DeliveryRecoveryPolicy.focus(
            role: field.flatMap { copyStringAttribute($0, kAXRoleAttribute as CFString) },
            subrole: field.flatMap { copyStringAttribute($0, kAXSubroleAttribute as CFString) },
            isTerminal: profile.kind == .terminalApp
        )
        let selectionMarkerRange = field.flatMap { copySelectedTextMarkerRange(from: $0) }
        return DeliveryTarget(
            application: app,
            window: window,
            field: field,
            focus: focus,
            windowTitle: title,
            browserURL: document,
            selectionMarkerRange: selectionMarkerRange
        )
    }

    private func copySelectedTextMarkerRange(from element: AXUIElement) -> AnyObject? {
        var markerRangeRef: AnyObject?
        guard AXUIElementCopyAttributeValue(
            element,
            "AXSelectedTextMarkerRange" as CFString,
            &markerRangeRef
        ) == .success else {
            return nil
        }
        return markerRangeRef
    }

    private func selectionMarkerRangeMatches(
        expected: AnyObject?,
        liveElement: AXUIElement?
    ) -> Bool {
        guard let expected,
              let liveElement,
              let live = copySelectedTextMarkerRange(from: liveElement) else {
            return false
        }
        return CFEqual(expected, live)
    }

    private func deliveryTargetFailure() -> DeliveryFailure? {
        guard let target = activeDeliveryTarget else { return nil }
        guard let app = target.application else { return .noFrontmostTarget }
        guard isFrontmost(app) else { return .destinationChanged }
        if target.focus == .unsuitable { return .unsuitableFocus }
        let axApp = makeApplicationAXElement(
            for: app.processIdentifier,
            timeout: Self.deliveryTargetMessagingTimeout
        )
        let currentWindow = copyElementAttribute(
            axApp,
            kAXFocusedWindowAttribute as CFString,
            timeout: Self.deliveryTargetMessagingTimeout
        )
        let currentField = copyElementAttribute(
            axApp,
            kAXFocusedUIElementAttribute as CFString,
            timeout: Self.deliveryTargetMessagingTimeout
        )
        let sameWindow = target.window.flatMap { old in currentWindow.map { CFEqual(old, $0) } }
        let sameField = target.field.flatMap { old in currentField.map { CFEqual(old, $0) } }
        if DeliveryRecoveryPolicy.destinationChanged(
            expectedPID: app.processIdentifier,
            currentPID: frontmostApplication()?.processIdentifier,
            sameWindow: sameWindow, sameField: sameField
        ) { return .destinationChanged }
        return nil
    }

    private func frontmostApplication() -> NSRunningApplication? {
        guard let application = NSWorkspace.shared.frontmostApplication,
              !application.isTerminated else {
            return nil
        }

        return application
    }

    private func isFrontmost(_ application: NSRunningApplication) -> Bool {
        NSWorkspace.shared.frontmostApplication?.processIdentifier == application.processIdentifier
    }

    private func syntheticInputTargetIsCurrent(
        _ expectedTargetApplication: NSRunningApplication?
    ) -> Bool {
        if let syntheticInputHooks {
            return syntheticInputHooks.targetIsCurrent(expectedTargetApplication)
        }
        return deliveryTargetFailure() == nil && Self.syntheticInputTargetMatches(
            expectedProcessIdentifier: expectedTargetApplication?.processIdentifier,
            frontmostProcessIdentifier: NSWorkspace.shared.frontmostApplication?.processIdentifier
        )
    }

    /// Last-resort sanity check for deliveries that cannot be verified via AX:
    /// synthetic events always go to the frontmost app, so if the target is no
    /// longer frontmost the text landed somewhere else (or nowhere).
    private func unverifiedDeliveryStayedOnTarget(
        _ targetApplication: NSRunningApplication?,
        bundleID: String?,
        method: String
    ) -> Bool {
        if let targetApplication, !isFrontmost(targetApplication) {
            debugLog("\(method) posted without baseline and \(bundleID ?? "target") is no longer frontmost — reporting failure")
            return false
        }
        guard deliveryTargetFailure() == nil else { return false }
        debugLog("\(method) posted without verification baseline — assuming success")
        return true
    }

    private static func syntheticKeyboardEventSource() -> CGEventSource? {
        let source = CGEventSource(stateID: .privateState)
        source?.setLocalEventsFilterDuringSuppressionState(
            [],
            state: .eventSuppressionStateSuppressionInterval
        )
        return source
    }

    static func syntheticDirectTypingEventSource() -> CGEventSource? {
        let source = CGEventSource(stateID: .privateState)
        source?.localEventsSuppressionInterval = 0
        source?.setLocalEventsFilterDuringSuppressionState(
            [.permitLocalMouseEvents, .permitLocalKeyboardEvents, .permitSystemDefinedEvents],
            state: .eventSuppressionStateSuppressionInterval
        )
        return source
    }

    private func isSecureInputActive() -> Bool {
        syntheticInputHooks?.isSecureInputActive() ?? IsSecureEventInputEnabled()
    }

    private func currentBlockingModifierFlags() -> CGEventFlags {
        syntheticInputHooks?.blockingModifierFlags() ?? Self.blockingSyntheticInputModifierFlags(
            from: CGEventSource.flagsState(.combinedSessionState)
        )
    }

    private func syntheticInputSleep(_ duration: Duration) async {
        if let syntheticInputHooks {
            await syntheticInputHooks.sleep(duration)
        } else {
            try? await Task.sleep(for: duration)
        }
    }

    /// Returns whether it had to wait, i.e. whether time passed since the
    /// caller last checked the target.
    @discardableResult
    private func waitForSyntheticInputModifiersToSettle() async -> Bool {
        for attempt in 0..<3 {
            let blockingFlags = currentBlockingModifierFlags()
            guard !blockingFlags.isEmpty else { return attempt > 0 }

            if attempt == 0 {
                debugLog("Waiting for hardware modifiers to settle before synthetic input: \(blockingFlags.rawValue)")
            }
            await syntheticInputSleep(.milliseconds(50))
        }

        let blockingFlags = currentBlockingModifierFlags()
        if !blockingFlags.isEmpty {
            debugLog("Posting synthetic input while hardware modifiers remain down: \(blockingFlags.rawValue)")
        }
        return true
    }

    /// Not private so the dispatch order can be tested through
    /// `syntheticInputHooks`.
    @MainActor
    func simulateCmdV(
        expectedTargetApplication: NSRunningApplication?,
        targetActivatedDuringDelivery: Bool,
        selectionRestoredDuringDelivery: Bool,
        preDispatchCheck: (() -> Bool)? = nil
    ) async -> Bool {
        guard syntheticInputTargetIsCurrent(expectedTargetApplication) else {
            debugLog("No frontmost target application for Cmd+V")
            lastDeliveryFailure = expectedTargetApplication == nil
                ? .noFrontmostTarget
                : .targetActivationFailed
            return false
        }

        guard !isSecureInputActive() else {
            debugLog("Secure Event Input is active; skipping Cmd+V")
            lastDeliveryFailure = .secureInputActive
            return false
        }

        // The target was just confirmed frontmost with the same window and
        // field. Only a target this delivery had to activate gets a pause.
        var suspendedSinceCheck = false
        let settleDelay = Self.preDispatchSettleDelay(
            targetActivatedDuringDelivery: targetActivatedDuringDelivery,
            selectionRestoredDuringDelivery: selectionRestoredDuringDelivery
        )
        if settleDelay > .zero {
            await syntheticInputSleep(settleDelay)
            suspendedSinceCheck = true
            guard !Task.isCancelled else { return false }

            guard !isSecureInputActive() else {
                debugLog("Secure Event Input became active before Cmd+V")
                lastDeliveryFailure = .secureInputActive
                return false
            }
        }

        if await waitForSyntheticInputModifiersToSettle() {
            suspendedSinceCheck = true
        }
        guard !Task.isCancelled else { return false }
        if Self.shouldRecheckTargetBeforeDispatch(suspendedSinceLastCheck: suspendedSinceCheck) {
            guard syntheticInputTargetIsCurrent(expectedTargetApplication) else {
                lastDeliveryFailure = .targetActivationFailed
                return false
            }
            guard !isSecureInputActive() else {
                lastDeliveryFailure = .secureInputActive
                return false
            }
        }
        if let preDispatchCheck, !preDispatchCheck() {
            lastDeliveryFailure = .destinationChanged
            return false
        }

        return syntheticInputHooks?.postPasteShortcut() ?? postPasteShortcutEvents()
    }

    @MainActor
    private func postPasteShortcutEvents() -> Bool {
        let vKey = Self.shortcutVirtualKeyCode(for: "v", fallback: CGKeyCode(kVK_ANSI_V))
        return postCommandKeyShortcutEvents(keyCode: vKey, actionLabel: "Cmd+V")
    }

    private func postUndoShortcutEvents() -> Bool {
        let zKey = Self.shortcutVirtualKeyCode(for: "z", fallback: CGKeyCode(kVK_ANSI_Z))
        return postCommandKeyShortcutEvents(keyCode: zKey, actionLabel: "Cmd+Z")
    }

    private func postCommandKeyShortcutEvents(keyCode: CGKeyCode, actionLabel: String) -> Bool {
        let src = Self.syntheticKeyboardEventSource()
        let commandKey: CGKeyCode = 55

        guard let commandDown = CGEvent(keyboardEventSource: src, virtualKey: commandKey, keyDown: true),
              let keyDown = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: src, virtualKey: keyCode, keyDown: false),
              let commandUp = CGEvent(keyboardEventSource: src, virtualKey: commandKey, keyDown: false)
        else {
            debugLog("CGEvent creation failed for \(actionLabel) (source \(src == nil ? "unavailable" : "ok"))")
            return false
        }

        commandDown.flags = .maskCommand
        keyDown.flags = .maskCommand
        keyUp.flags   = .maskCommand
        commandUp.flags = []

        commandDown.post(tap: .cghidEventTap)
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        commandUp.post(tap: .cghidEventTap)

        return true
    }

    @MainActor
    private func simulateCmdC(
        expectedTargetApplication: NSRunningApplication?
    ) async -> Bool {
        guard syntheticInputTargetIsCurrent(expectedTargetApplication) else {
            debugLog("No frontmost target application for Cmd+C")
            lastDeliveryFailure = expectedTargetApplication == nil
                ? .noFrontmostTarget
                : .targetActivationFailed
            return false
        }

        guard !isSecureInputActive() else {
            debugLog("Secure Event Input is active; skipping Cmd+C")
            lastDeliveryFailure = .secureInputActive
            return false
        }

        try? await Task.sleep(for: .milliseconds(50))

        guard !isSecureInputActive() else {
            debugLog("Secure Event Input became active before Cmd+C")
            lastDeliveryFailure = .secureInputActive
            return false
        }

        await waitForSyntheticInputModifiersToSettle()
        guard syntheticInputTargetIsCurrent(expectedTargetApplication) else {
            lastDeliveryFailure = .targetActivationFailed
            return false
        }
        guard !isSecureInputActive() else {
            lastDeliveryFailure = .secureInputActive
            return false
        }

        let src = Self.syntheticKeyboardEventSource()
        let commandKey: CGKeyCode = 55
        let cKey = Self.shortcutVirtualKeyCode(for: "c", fallback: CGKeyCode(kVK_ANSI_C))

        guard let commandDown = CGEvent(keyboardEventSource: src, virtualKey: commandKey, keyDown: true),
              let keyDown = CGEvent(keyboardEventSource: src, virtualKey: cKey, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: src, virtualKey: cKey, keyDown: false),
              let commandUp = CGEvent(keyboardEventSource: src, virtualKey: commandKey, keyDown: false)
        else {
            debugLog("CGEvent creation failed for Cmd+C (source \(src == nil ? "unavailable" : "ok"))")
            return false
        }

        commandDown.flags = .maskCommand
        keyDown.flags = .maskCommand
        keyUp.flags = .maskCommand
        commandUp.flags = []

        commandDown.post(tap: .cghidEventTap)
        keyDown.post(tap: .cghidEventTap)
        keyUp.post(tap: .cghidEventTap)
        commandUp.post(tap: .cghidEventTap)

        return true
    }

    /// Resolves the hardware virtual keycode producing `character` under the
    /// active keyboard layout (falling back to the active ASCII-capable layout,
    /// then `fallback`). TIS APIs assert main-thread execution, so non-main callers
    /// return `fallback` directly.
    private static let virtualKeyCodeCache = OSAllocatedUnfairLock<[String: CGKeyCode]>(initialState: [:])

    private static func inputSourceCacheID(_ source: TISInputSource) -> String? {
        guard let raw = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else {
            return nil
        }
        return Unmanaged<AnyObject>.fromOpaque(raw).takeUnretainedValue() as? String
    }

    static func shortcutVirtualKeyCode(
        for character: Character,
        fallback: CGKeyCode,
        isMainThread: Bool = Thread.isMainThread
    ) -> CGKeyCode {
        guard isMainThread else { return fallback }

        let currentSource = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue()
        let asciiSource = currentSource == nil
            ? TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
            : nil
        let cacheKey: String? = (currentSource ?? asciiSource).flatMap(inputSourceCacheID).map {
            "\($0)|\(LMGetKbdType())|\(String(character).lowercased())"
        }
        if let cacheKey, let cached = virtualKeyCodeCache.withLock({ $0[cacheKey] }) {
            return cached
        }

        if let currentSource,
           let keyCode = shortcutVirtualKeyCode(for: character, inInputSource: currentSource) {
            if let cacheKey {
                virtualKeyCodeCache.withLock {
                    if $0.count >= 64 { $0.removeAll(keepingCapacity: true) }
                    $0[cacheKey] = keyCode
                }
            }
            return keyCode
        }
        let resolvedAscii = asciiSource ?? TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue()
        if let resolvedAscii,
           let keyCode = shortcutVirtualKeyCode(for: character, inInputSource: resolvedAscii) {
            if let cacheKey {
                virtualKeyCodeCache.withLock {
                    if $0.count >= 64 { $0.removeAll(keepingCapacity: true) }
                    $0[cacheKey] = keyCode
                }
            }
            return keyCode
        }
        return fallback
    }

    static func shortcutVirtualKeyCode(
        for character: Character,
        inInputSource source: TISInputSource
    ) -> CGKeyCode? {
        withExtendedLifetime(source) {
            guard let layoutDataRef = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
                return nil
            }
            let cfObj = Unmanaged<AnyObject>.fromOpaque(layoutDataRef).takeUnretainedValue()
            guard CFGetTypeID(cfObj) == CFDataGetTypeID() else {
                return nil
            }
            let layoutData = unsafeBitCast(cfObj, to: CFData.self)
            return shortcutVirtualKeyCode(for: character, inLayoutData: layoutData)
        }
    }

    static func shortcutVirtualKeyCode(
        for character: Character,
        inLayoutData layoutData: CFData,
        keyboardType: UInt32 = UInt32(LMGetKbdType())
    ) -> CGKeyCode? {
        // Probe with Command active first so hybrid layouts like Dvorak-QWERTY Cmd
        // and non-Latin layouts resolve to their Command-layer ASCII bindings.
        if let commandMapped = shortcutVirtualKeyCode(
            for: character,
            inLayoutData: layoutData,
            modifierKeyState: UInt32(cmdKey >> 8),
            keyboardType: keyboardType
        ) {
            return commandMapped
        }
        return shortcutVirtualKeyCode(
            for: character,
            inLayoutData: layoutData,
            modifierKeyState: 0,
            keyboardType: keyboardType
        )
    }

    static func shortcutVirtualKeyCode(
        for character: Character,
        inLayoutData layoutData: CFData,
        modifierKeyState: UInt32,
        keyboardType: UInt32
    ) -> CGKeyCode? {
        guard CFDataGetLength(layoutData) >= MemoryLayout<UCKeyboardLayout>.size,
              let layoutBytes = CFDataGetBytePtr(layoutData) else {
            return nil
        }
        let layoutPtr = UnsafeRawPointer(layoutBytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        let target = String(character).lowercased()

        for keyCode in 0..<128 {
            var deadKeyState: UInt32 = 0
            var chars = [UniChar](repeating: 0, count: 4)
            var length = 0
            let status = UCKeyTranslate(
                layoutPtr,
                UInt16(keyCode),
                UInt16(kUCKeyActionDown),
                modifierKeyState,
                keyboardType,
                OptionBits(kUCKeyTranslateNoDeadKeysMask),
                &deadKeyState,
                chars.count,
                &length,
                &chars
            )
            if status == noErr, length > 0 {
                let produced = String(utf16CodeUnits: chars, count: length).lowercased()
                if produced == target {
                    return CGKeyCode(keyCode)
                }
            }
        }
        return nil
    }

    // MARK: - Pasteboard snapshot

    struct PasteboardSnapshot: Equatable {
        let items: [[NSPasteboard.PasteboardType: Data]]
    }

    enum PasteboardSnapshotSkipReason: Equatable {
        case itemCountExceeded
        case typeCountExceeded
        case deferredFilePromise
        case unsupportedOrHeavyType(String)
        case byteLimitExceeded
    }

    enum PasteboardSnapshotOutcome: Equatable {
        case captured(PasteboardSnapshot)
        case skipped(PasteboardSnapshotSkipReason)
        case readFailed

        var snapshot: PasteboardSnapshot? {
            guard case .captured(let snapshot) = self else { return nil }
            return snapshot
        }
    }

    struct PasteboardWrite: Equatable {
        let snapshot: PasteboardSnapshot?
        let restoreChangeCount: Int?
    }

    enum PasteboardPreparation: Equatable {
        case prepared(PasteboardWrite)
        case clipboardPreservationBlocked
        case writeFailed
    }

    @MainActor
    func preparePasteboardForPaste(text: String, restoreClipboard: Bool) -> PasteboardPreparation {
        let pasteboard = self.pasteboard
        let snapshot: PasteboardSnapshot?
        if restoreClipboard {
            deliveryClipboardSnapshotAttempted = true
            guard case .captured(let capturedSnapshot) = snapshotPasteboardOutcome(pasteboard) else {
                return .clipboardPreservationBlocked
            }
            snapshot = capturedSnapshot
        } else {
            snapshot = nil
        }
        guard write(
            text: text,
            to: pasteboard,
            transient: restoreClipboard,
            rollbackSnapshot: snapshot
        ) else {
            return .writeFailed
        }
        deliveryClipboardChangeCount = pasteboard.changeCount
        if deliveryPreviousClipboard == nil { deliveryPreviousClipboard = snapshot }

        return .prepared(PasteboardWrite(
            snapshot: snapshot,
            restoreChangeCount: snapshot != nil ? pasteboard.changeCount : nil
        ))
    }

    static func isSnapshotMaterializationAllowed(for type: NSPasteboard.PasteboardType) -> Bool {
        if deferredPromisePasteboardTypes.contains(type)
            || type.rawValue.localizedCaseInsensitiveContains("promise") {
            return false
        }
        if safeLightweightPasteboardTypes.contains(type) {
            return true
        }
        guard let utType = UTType(type.rawValue), utType.isDeclared else {
            return false
        }
        let heavyTypes: [UTType] = [
            .image, .pdf, .audiovisualContent, .archive,
            .rtfd, .flatRTFD, .webArchive, .diskImage,
        ]
        if heavyTypes.contains(where: { utType.conforms(to: $0) }) {
            return false
        }
        return utType.conforms(to: .text) || utType.conforms(to: .url)
    }

    func snapshotPasteboard(_ pb: NSPasteboard) -> PasteboardSnapshot? {
        snapshotPasteboardOutcome(pb).snapshot
    }

    func snapshotPasteboardOutcome(_ pb: NSPasteboard) -> PasteboardSnapshotOutcome {
        guard let pbItems = Self.safePasteboardItems(from: pb) else {
            return .readFailed
        }
        if pbItems.isEmpty {
            return .captured(PasteboardSnapshot(items: []))
        }
        guard pbItems.count <= maxPasteboardSnapshotItems else {
            debugLog("Skipping pasteboard snapshot: item count \(pbItems.count) exceeds cap \(maxPasteboardSnapshotItems)")
            return .skipped(.itemCountExceeded)
        }

        // First pass: validate every item's type list before requesting any
        // representation bytes so lazy image/binary/promise providers never
        // materialize payloads on the main actor.
        var typesPerItem: [[NSPasteboard.PasteboardType]] = []
        typesPerItem.reserveCapacity(pbItems.count)
        for item in pbItems {
            guard let advertisedTypes = Self.safePasteboardTypes(from: item) else {
                return .readFailed
            }
            let types = advertisedTypes.filter { !Self.snapshotOmittedPasteboardTypes.contains($0) }
            guard types.count <= maxPasteboardTypesPerItem else {
                debugLog("Skipping pasteboard snapshot: type count \(types.count) exceeds cap \(maxPasteboardTypesPerItem)")
                return .skipped(.typeCountExceeded)
            }
            if types.contains(where: { Self.deferredPromisePasteboardTypes.contains($0) || $0.rawValue.localizedCaseInsensitiveContains("promise") }) {
                debugLog("Skipping pasteboard snapshot: item contains deferred file promise")
                return .skipped(.deferredFilePromise)
            }
            if let blockedType = types.first(where: { !Self.isSnapshotMaterializationAllowed(for: $0) }) {
                debugLog("Skipping pasteboard snapshot: unsupported or heavy type \(blockedType.rawValue)")
                return .skipped(.unsupportedOrHeavyType(blockedType.rawValue))
            }
            typesPerItem.append(types)
        }

        var items: [[NSPasteboard.PasteboardType: Data]] = []
        items.reserveCapacity(pbItems.count)
        var totalBytes = 0

        for (item, types) in zip(pbItems, typesPerItem) {
            var dict: [NSPasteboard.PasteboardType: Data] = [:]
            dict.reserveCapacity(types.count)
            for type in types {
                let result: (data: Data?, failed: Bool) = autoreleasepool {
                    Self.safePasteboardData(from: item, for: type)
                }
                if result.failed {
                    return .readFailed
                }
                guard let data = result.data else {
                    debugLog("Pasteboard snapshot read returned nil for advertised type \(type.rawValue)")
                    return .readFailed
                }
                guard data.count <= maxPasteboardSnapshotBytes - totalBytes else {
                    debugLog("Skipping pasteboard snapshot: payload exceeds \(maxPasteboardSnapshotBytes) byte cap")
                    return .skipped(.byteLimitExceeded)
                }
                totalBytes += data.count
                dict[type] = data
            }
            items.append(dict)
        }
        return .captured(PasteboardSnapshot(items: items))
    }

    func restorePasteboard(_ pb: NSPasteboard, snapshot: PasteboardSnapshot) {
        pb.clearContents()
        let pbItems = snapshot.items.map { dict -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in dict {
                item.setData(data, forType: type)
            }
            return item
        }
        if !pbItems.isEmpty {
            pb.writeObjects(pbItems)
        }
    }

    @MainActor
    private func scheduleClipboardRestoreIfNeeded(
        after pasteboardWrite: PasteboardWrite,
        deliveryVerified: Bool = true
    ) {
        // A dispatched but unverified paste must remain manually recoverable.
        guard deliveryVerified, !lastDeliveryVerificationDowngraded else { return }
        guard let snapshot = pasteboardWrite.snapshot,
              let expectedChangeCount = pasteboardWrite.restoreChangeCount else {
            return
        }

        let pasteboard = self.pasteboard
        let restoreDelay = clipboardRestoreDelay
        Task { @MainActor in
            try? await Task.sleep(for: restoreDelay)
            let stillOwned = pasteboard.changeCount == expectedChangeCount
                && Self.hasTransientPasteboardMarker(pasteboard)
            restorePasteboardIfStillOwned(
                pasteboard,
                snapshot: snapshot,
                expectedChangeCount: expectedChangeCount
            )
            if stillOwned, deliveryClipboardChangeCount == expectedChangeCount {
                deliveryClipboardChangeCount = pasteboard.changeCount
            }
        }
    }

    @MainActor
    private func restoreClipboardIfNeeded(after pasteboardWrite: PasteboardWrite) {
        guard let snapshot = pasteboardWrite.snapshot,
              let expectedChangeCount = pasteboardWrite.restoreChangeCount else {
            return
        }

        let owned = self.pasteboard.changeCount == expectedChangeCount
            && Self.hasTransientPasteboardMarker(self.pasteboard)
        restorePasteboardIfStillOwned(
            self.pasteboard,
            snapshot: snapshot,
            expectedChangeCount: expectedChangeCount
        )
        if owned { deliveryClipboardChangeCount = self.pasteboard.changeCount }
    }

    private func restorePasteboardIfStillOwned(
        _ pb: NSPasteboard,
        snapshot: PasteboardSnapshot,
        expectedChangeCount: Int
    ) {
        guard pb.changeCount == expectedChangeCount else { return }
        guard Self.hasTransientPasteboardMarker(pb) else { return }
        restorePasteboard(pb, snapshot: snapshot)
    }

    // MARK: - Recovery clipboard hold

    /// An unrequested recovery copy holds the clipboard only briefly, so a
    /// failed paste doesn't permanently replace what the user had copied.
    /// The window is a quick ⌘V; after it, the paste-last-dictation shortcut
    /// and History remain the recovery path.
    private struct RecoveryClipboardHold {
        let id: UUID
        let previous: PasteboardSnapshot
        let changeCount: Int
        /// nil holds the copy until the user copies something else or the
        /// next delivery starts.
        let deadline: ContinuousClock.Instant?
    }

    /// Time left before the previous clipboard returns, or nil when the
    /// clipboard holds no timed recovery copy. An untimed hold reports nil:
    /// ⌘V keeps pasting the dictation until the user copies something else.
    @MainActor
    var recoveryClipboardHoldRemaining: Duration? {
        guard let hold = recoveryClipboardHold,
              let deadline = hold.deadline,
              pasteboard.changeCount == hold.changeCount else { return nil }
        return max(.zero, deadline - .now)
    }

    /// The last delivery's recovery copy is still what ⌘V would paste.
    @MainActor
    var recoveryCopyIsOnClipboard: Bool {
        recoveryCopyChangeCount == pasteboard.changeCount
    }

    @MainActor
    private func beginRecoveryClipboardHold(previous: PasteboardSnapshot, duration: Duration?) {
        let hold = RecoveryClipboardHold(
            id: UUID(),
            previous: previous,
            changeCount: pasteboard.changeCount,
            deadline: duration.map { .now + $0 }
        )
        recoveryClipboardHold = hold
        if let duration {
            scheduleRecoveryClipboardHoldEnd(hold.id, after: duration)
        }
    }

    /// The user pasted the recovery copy, so it has done its job. The hold
    /// takes a new id so its original deadline, which may be only a few
    /// milliseconds away, can't revert the clipboard before the target reads it.
    @MainActor
    func recoveryClipboardWasPasted() {
        guard let hold = recoveryClipboardHold else { return }
        let graced = RecoveryClipboardHold(
            id: UUID(),
            previous: hold.previous,
            changeCount: hold.changeCount,
            deadline: .now + recoveryClipboardPasteGrace
        )
        recoveryClipboardHold = graced
        scheduleRecoveryClipboardHoldEnd(graced.id, after: recoveryClipboardPasteGrace)
    }

    @MainActor
    private func scheduleRecoveryClipboardHoldEnd(_ id: UUID, after delay: Duration) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: delay)
            self?.endRecoveryClipboardHold(ifStill: id)
        }
    }

    /// Restores the previous clipboard unless the user has copied something
    /// since, in which case their newer copy wins.
    @MainActor
    func endRecoveryClipboardHold(ifStill id: UUID? = nil) {
        guard let hold = recoveryClipboardHold, id == nil || hold.id == id else { return }
        recoveryClipboardHold = nil
        guard pasteboard.changeCount == hold.changeCount else { return }
        restorePasteboard(pasteboard, snapshot: hold.previous)
    }

    static func hasTransientPasteboardMarker(_ pb: NSPasteboard) -> Bool {
        for item in safePasteboardItems(from: pb) ?? [] {
            if (safePasteboardTypes(from: item) ?? []).contains(Self.transientType) {
                return true
            }
        }
        return false
    }

    private static func safePasteboardItems(from pb: NSPasteboard) -> [NSPasteboardItem]? {
        var exception: NSException?
        let items = ObjCSafePasteboardItems(pb, &exception)
        logPasteboardException(exception, operation: "read items")
        return exception == nil ? items : nil
    }

    private static func safePasteboardTypes(from item: NSPasteboardItem) -> [NSPasteboard.PasteboardType]? {
        var exception: NSException?
        let types = ObjCSafePasteboardTypes(item, &exception)
        logPasteboardException(exception, operation: "read types")
        return exception == nil ? types : nil
    }

    private static func safePasteboardData(
        from item: NSPasteboardItem,
        for type: NSPasteboard.PasteboardType
    ) -> (data: Data?, failed: Bool) {
        var exception: NSException?
        let data = ObjCSafePasteboardItemData(item, type, &exception) as Data?
        logPasteboardException(exception, operation: "read data for \(type.rawValue)")
        return (data, exception != nil)
    }

    private static func logPasteboardException(_ exception: NSException?, operation: String) {
        guard let exception else { return }
        log.error("Pasteboard \(operation, privacy: .public) threw \(exception.name.rawValue, privacy: .public): \(exception.reason ?? "no reason", privacy: .public)")
    }

    // Regex matching Markdown links: [label](url)
    private static let markdownLinkPattern = try! NSRegularExpression(
        pattern: #"\[([^\]]+)\]\(([^)]+)\)"#
    )

    static func hasMarkdownLinks(_ text: String) -> Bool {
        containsMarkdownLinks(text)
    }

    private static func containsMarkdownLinks(_ text: String) -> Bool {
        markdownLinkPattern.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    /// Final plain-text transform applied after smart spacing and before any
    /// delivery method receives the text.
    static func effectiveInsertedPlainText(afterSmartSpacing text: String) -> String {
        strippingMarkdownLinks(text)
    }

    /// Strips Markdown link syntax, keeping only the label text.
    private static func strippingMarkdownLinks(_ text: String) -> String {
        let range = NSRange(text.startIndex..., in: text)
        return markdownLinkPattern.stringByReplacingMatches(
            in: text,
            range: range,
            withTemplate: "$1"
        )
    }

    /// Formats text for direct-typing fallback when clipboard-based rich HTML
    /// link pasting is unavailable, preserving link URLs instead of dropping them.
    static func directTypingTextPreservingLinks(from text: String) -> String {
        guard containsMarkdownLinks(text) else { return text }
        let range = NSRange(text.startIndex..., in: text)
        let matches = markdownLinkPattern.matches(in: text, range: range)
        let nsText = text as NSString
        var output = ""
        var currentLocation = 0
        for match in matches {
            let prefixLength = match.range.location - currentLocation
            if prefixLength > 0 {
                output += nsText.substring(with: NSRange(location: currentLocation, length: prefixLength))
            }
            let label = nsText.substring(with: match.range(at: 1))
            let url = nsText.substring(with: match.range(at: 2))
            let isFooterLink = label.trimmingCharacters(in: .whitespacesAndNewlines)
                .caseInsensitiveCompare("Resonant") == .orderedSame
                && EmailSignatureSupport.isSignatureFooterURL(url)
            if isFooterLink || label == url {
                output += label
            } else {
                output += "\(label) (\(url))"
            }
            currentLocation = match.range.location + match.range.length
        }
        if currentLocation < nsText.length {
            output += nsText.substring(with: NSRange(location: currentLocation, length: nsText.length - currentLocation))
        }
        return output
    }

    static func htmlFromMarkdownLinks(_ text: String) -> String {
        let normalizedText = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let range = NSRange(normalizedText.startIndex..., in: normalizedText)
        let matches = markdownLinkPattern.matches(in: normalizedText, range: range)
        let nsText = normalizedText as NSString

        var htmlBody = ""
        var currentLocation = 0

        for match in matches {
            let prefixLength = match.range.location - currentLocation
            if prefixLength > 0 {
                let prefixRange = NSRange(location: currentLocation, length: prefixLength)
                htmlBody += htmlEscapedText(nsText.substring(with: prefixRange))
            }

            let label = nsText.substring(with: match.range(at: 1))
            let url = nsText.substring(with: match.range(at: 2))
            htmlBody += #"<a href="\#(htmlEscapedAttribute(url))">\#(htmlEscapedText(label))</a>"#
            currentLocation = match.range.location + match.range.length
        }

        if currentLocation < nsText.length {
            let suffixRange = NSRange(location: currentLocation, length: nsText.length - currentLocation)
            htmlBody += htmlEscapedText(nsText.substring(with: suffixRange))
        }

        return htmlDocument(body: htmlBody)
    }

    private static func htmlDocument(body htmlBody: String) -> String {
        """
        <html><head><meta charset="utf-8"><style>body{margin:0}.resonant-paste{font:inherit;font-family:inherit;font-size:inherit;color:inherit}.resonant-paste a{font:inherit;font-family:inherit;font-size:inherit;color:#0000EE;text-decoration:underline}</style></head><body><span class="resonant-paste">\(htmlBody)</span></body></html>
        """
    }

    private static func htmlEscapedText(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
            .replacingOccurrences(of: "\n", with: "<br>")
    }

    private static func htmlEscapedAttribute(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    private static func setHTMLRepresentation(forHTML html: String, on pasteboard: NSPasteboard) {
        guard let htmlData = html.data(using: .utf8) else {
            log.error("HTML pasteboard representation skipped — UTF-8 encoding failed")
            return
        }
        if !pasteboard.setData(htmlData, forType: .html) {
            log.error("Pasteboard rejected HTML representation write — falling back to plain text only")
        }
    }

    private func write(
        text: String,
        to pasteboard: NSPasteboard,
        transient: Bool,
        rollbackSnapshot: PasteboardSnapshot? = nil,
        renderMarkdownLinks: Bool = true
    ) -> Bool {
        let clearedChangeCount = pasteboard.clearContents()

        let range = NSRange(text.startIndex..., in: text)
        let hasLinks = Self.containsMarkdownLinks(text)

        let wroteString: Bool
        if renderMarkdownLinks && hasLinks {
            let html = Self.htmlFromMarkdownLinks(text)
            Self.setHTMLRepresentation(forHTML: html, on: pasteboard)

            // Plain-text fallback: strip markdown syntax → just the label
            let plainText = Self.markdownLinkPattern.stringByReplacingMatches(
                in: text,
                range: range,
                withTemplate: "$1"
            )
            wroteString = pasteboardStringWriter?(pasteboard, plainText)
                ?? pasteboard.setString(plainText, forType: .string)
        } else {
            wroteString = pasteboardStringWriter?(pasteboard, text)
                ?? pasteboard.setString(text, forType: .string)
        }

        if !wroteString {
            Self.log.error("Pasteboard rejected string write (length=\(text.count)) — delivery will fail")
            if let rollbackSnapshot, pasteboard.changeCount == clearedChangeCount {
                restorePasteboard(pasteboard, snapshot: rollbackSnapshot)
            }
            return false
        }
        if transient, !pasteboard.setData(Data(), forType: Self.transientType) {
            Self.log.error("Pasteboard rejected transient marker write — clipboard restore may be skipped")
        }
        return true
    }
}

// MARK: - String chunking helper

private extension String {
    func chunked(into size: Int) -> [String] {
        var result: [String] = []
        var start = startIndex
        while start < endIndex {
            let end = index(start, offsetBy: size, limitedBy: endIndex) ?? endIndex
            result.append(String(self[start..<end]))
            start = end
        }
        return result
    }
}
