import AppKit
import CoreGraphics
import XCTest
@testable import Resonant

final class PasteManagerTests: XCTestCase {

    func testDeliveryOutcomeSeparatesPasteFromAutoSend() {
        let pastedOnly = PasteManager.DeliveryOutcome(
            delivered: true,
            sent: false,
            receipt: nil
        )
        let sent = PasteManager.DeliveryOutcome(
            delivered: true,
            sent: true,
            receipt: nil
        )

        XCTAssertTrue(pastedOnly.delivered)
        XCTAssertFalse(pastedOnly.sent)
        XCTAssertTrue(sent.delivered)
        XCTAssertTrue(sent.sent)
        XCTAssertNotEqual(pastedOnly.deliveryAttemptID, sent.deliveryAttemptID)
        XCTAssertNil(pastedOnly.requestedText)
        XCTAssertNil(pastedOnly.effectiveInsertedText)
    }

    /// The system Accessibility sheet is raised at most once per launch. A user
    /// who dismissed it once used to get a fresh sheet on every dictation; the
    /// copied-to-clipboard fallback toast carries the remediation copy instead.
    func testAccessibilitySheetIsRaisedAtMostOncePerLaunch() {
        let first = PasteManager.accessibilityTrustDecision(
            previouslyGranted: false,
            hasPromptedThisLaunch: false
        )
        XCTAssertTrue(first.presentsSystemPrompt)
        XCTAssertEqual(first.failure, .accessibilityPermissionRequired)

        let second = PasteManager.accessibilityTrustDecision(
            previouslyGranted: false,
            hasPromptedThisLaunch: true
        )
        XCTAssertFalse(second.presentsSystemPrompt)
        XCTAssertEqual(second.failure, .accessibilityPermissionRequired)
    }

    /// A grant that existed and vanished is a post-update signature invalidation,
    /// which needs its own remediation copy — and still gets one re-prompt.
    func testStaleGrantKeepsItsOwnFailureAndFirstPrompt() {
        let stale = PasteManager.accessibilityTrustDecision(
            previouslyGranted: true,
            hasPromptedThisLaunch: false
        )
        XCTAssertEqual(stale.failure, .accessibilityPermissionStale)
        XCTAssertTrue(stale.presentsSystemPrompt)

        let staleAfterPrompt = PasteManager.accessibilityTrustDecision(
            previouslyGranted: true,
            hasPromptedThisLaunch: true
        )
        XCTAssertEqual(staleAfterPrompt.failure, .accessibilityPermissionStale)
        XCTAssertFalse(staleAfterPrompt.presentsSystemPrompt)
    }

    @MainActor
    func testNoOpDeliveryStillCreatesOneAttemptAndCarriesRequestedText() async {
        let outcome = await PasteManager().deliverWithOutcome(
            text: "requested text",
            copyToClipboard: false,
            autoPaste: false,
            autoSend: false,
            targetApplication: nil
        )

        XCTAssertTrue(outcome.delivered)
        XCTAssertEqual(outcome.requestedText, "requested text")
        XCTAssertNil(outcome.effectiveInsertedText)
    }

    func testDeliveryOutcomeCarriesPostSpacingPostMarkdownEffectiveText() throws {
        let requestedText = "[Open docs](https://example.com)"
        let smartSpacedText = PasteManager.adjustTextForInsertionContext(
            requestedText,
            textBeforeCursor: "Existing text",
            continuesFromOurInsertion: true
        )
        let effectiveText = PasteManager.effectiveInsertedPlainText(
            afterSmartSpacing: smartSpacedText
        )
        let anchoredInsertion = try XCTUnwrap(PasteManager.makeUTF16InsertionAnchor(
            baselineValue: "Existing text tail",
            selectedRange: SelectionRange(location: 13, length: 0),
            postDeliveryValue: "Existing text Open docs tail"
        ))
        let fingerprint = ContextTargetFingerprint(
            role: kAXTextAreaRole,
            subrole: "AXStandardTextArea",
            isSensitiveInput: false,
            identifierToken: "composer",
            titleToken: "message",
            descriptionToken: nil,
            placeholderToken: "write",
            helpToken: nil,
            frameBucket: "1:2:3:4",
            selectedRangeBucket: "0:0"
        )
        let attribution = try XCTUnwrap(PasteManager.makeDeliveryAttribution(
            targetProcessIdentifier: 42,
            targetBundleIdentifier: "com.example.editor",
            targetFingerprint: fingerprint,
            anchor: anchoredInsertion.anchor,
            preDeliveryFieldUTF16Length: 18
        ))
        let attemptID = UUID()

        let outcome = PasteManager.DeliveryOutcome(
            delivered: true,
            receipt: nil,
            deliveryAttemptID: attemptID,
            requestedText: requestedText,
            effectiveInsertedText: effectiveText,
            targetObservedSettledText: anchoredInsertion.targetObservedInsertedText,
            deliveryAttribution: attribution
        )

        XCTAssertEqual(smartSpacedText, " [Open docs](https://example.com)")
        XCTAssertEqual(outcome.deliveryAttemptID, attemptID)
        XCTAssertEqual(outcome.requestedText, requestedText)
        XCTAssertEqual(outcome.effectiveInsertedText, " Open docs")
        XCTAssertEqual(outcome.targetObservedSettledText, " Open docs")
        XCTAssertNil(outcome.receipt)
        XCTAssertEqual(outcome.deliveryAttribution, attribution)
        XCTAssertEqual(outcome.targetProcessIdentifier, 42)
        XCTAssertEqual(outcome.targetBundleIdentifier, "com.example.editor")
    }

    func testStyleResolverUsesEffectiveThenPrefersTargetObservedInsertionBaseline() {
        let provenance = StyleApplicationProvenance(
            openingCase: StyleRuleApplication(.sentenceCase, disposition: .alreadyConformed),
            trailingPeriod: StyleRuleApplication(.require, disposition: .alreadyConformed)
        )
        let effectiveOnly = PasteManager.DeliveryOutcome(
            delivered: true,
            receipt: nil,
            requestedText: "Hello.",
            effectiveInsertedText: " hello."
        )
        let effectivePolicy = StyleDeliveryProvenanceResolver.appliedPolicyAtDelivery(
            provenance: provenance,
            localPostProcessedText: "Hello.",
            resolvedText: "Hello.",
            requestedDeliveryText: "Hello.",
            stageTrace: .localOnly,
            deliveryOutcome: effectiveOnly
        )
        XCTAssertNil(effectivePolicy.openingCase, "smart spacing lowercased the actual opening")
        XCTAssertEqual(effectivePolicy.trailingPeriod, .require)

        let observedWins = PasteManager.DeliveryOutcome(
            delivered: true,
            receipt: nil,
            requestedText: "Hello.",
            effectiveInsertedText: " hello.",
            targetObservedSettledText: " Hello?"
        )
        let observedPolicy = StyleDeliveryProvenanceResolver.appliedPolicyAtDelivery(
            provenance: provenance,
            localPostProcessedText: "Hello.",
            resolvedText: "Hello.",
            requestedDeliveryText: "Hello.",
            stageTrace: .localOnly,
            deliveryOutcome: observedWins
        )
        XCTAssertEqual(observedPolicy.openingCase, .sentenceCase)
        XCTAssertNil(observedPolicy.trailingPeriod, "observed question invalidates effective period")

        let noInsertionBaseline = PasteManager.DeliveryOutcome(
            delivered: true,
            receipt: nil,
            requestedText: "Hello."
        )
        XCTAssertEqual(
            StyleDeliveryProvenanceResolver.appliedPolicyAtDelivery(
                provenance: provenance,
                localPostProcessedText: "Hello.",
                resolvedText: "Hello.",
                requestedDeliveryText: "Hello.",
                stageTrace: .localOnly,
                deliveryOutcome: noInsertionBaseline
            ),
            .none
        )
    }

    func testSyntheticInputRequiresResolvedTargetToRemainFrontmost() {
        XCTAssertTrue(PasteManager.syntheticInputTargetMatches(
            expectedProcessIdentifier: 42,
            frontmostProcessIdentifier: 42
        ))
        XCTAssertFalse(PasteManager.syntheticInputTargetMatches(
            expectedProcessIdentifier: 42,
            frontmostProcessIdentifier: 7
        ))
        XCTAssertFalse(PasteManager.syntheticInputTargetMatches(
            expectedProcessIdentifier: 42,
            frontmostProcessIdentifier: nil
        ))
    }

    func testCorrectionReceiptRequiresObservedFieldChange() {
        XCTAssertFalse(PasteManager.shouldIssueCorrectionReceipt(
            baselineValue: "selected text",
            postDeliveryValue: "selected text"
        ))
        XCTAssertTrue(PasteManager.shouldIssueCorrectionReceipt(
            baselineValue: "selected text",
            postDeliveryValue: "dictated text"
        ))
    }

    func testPasteShortcutPostsWithoutPauseWhenTargetWasAlreadyFrontmost() {
        XCTAssertEqual(
            PasteManager.preDispatchSettleDelay(
                targetActivatedDuringDelivery: false,
                selectionRestoredDuringDelivery: false
            ),
            .zero
        )
        XCTAssertEqual(
            PasteManager.preDispatchSettleDelay(
                targetActivatedDuringDelivery: true,
                selectionRestoredDuringDelivery: false
            ),
            .milliseconds(50)
        )
        XCTAssertEqual(
            PasteManager.preDispatchSettleDelay(
                targetActivatedDuringDelivery: false,
                selectionRestoredDuringDelivery: true
            ),
            .milliseconds(50)
        )
    }

    func testTargetIsRecheckedBeforeDispatchOnlyAfterTimeHasPassed() {
        XCTAssertFalse(PasteManager.shouldRecheckTargetBeforeDispatch(suspendedSinceLastCheck: false))
        XCTAssertTrue(PasteManager.shouldRecheckTargetBeforeDispatch(suspendedSinceLastCheck: true))
    }

    func testAccessibilityWriteStrategyIsLearnedOnlyForPlainAutomaticDelivery() {
        XCTAssertTrue(PasteManager.shouldLearnAccessibilityWriteStrategy(
            deliveryMode: .automatic, isSelectionTransform: false
        ))
        XCTAssertFalse(PasteManager.shouldLearnAccessibilityWriteStrategy(
            deliveryMode: .automatic, isSelectionTransform: true
        ))
        for mode in [PasteDeliveryMode.accessibility, .clipboard, .directTyping] {
            XCTAssertFalse(PasteManager.shouldLearnAccessibilityWriteStrategy(
                deliveryMode: mode, isSelectionTransform: false
            ), "\(mode)")
        }
    }

    // MARK: Dispatch path (through the synthetic-input hooks)

    @MainActor
    private final class DispatchProbe {
        var events: [String] = []
        var targetIsCurrent = true
        var secureInputActive = false
        var blockingFlags: CGEventFlags = []
        /// Runs while the dispatch path is suspended in a sleep.
        var duringSleep: (() -> Void)?

        func manager() -> PasteManager {
            // The dispatch path never touches the pasteboard.
            let manager = PasteManager()
            manager.syntheticInputHooks = .init(
                targetIsCurrent: { _ in self.events.append("target"); return self.targetIsCurrent },
                isSecureInputActive: { self.events.append("secure"); return self.secureInputActive },
                blockingModifierFlags: { self.events.append("modifiers"); return self.blockingFlags },
                sleep: { duration in
                    self.events.append("sleep \(duration.components.attoseconds / 1_000_000_000_000_000)ms")
                    self.duringSleep?()
                },
                postPasteShortcut: { self.events.append("post"); return true }
            )
            return manager
        }
    }

    @MainActor
    func testPasteShortcutToAnAlreadyFrontmostTargetPostsAfterOneCheckAndNoSleep() async {
        let probe = DispatchProbe()
        let posted = await probe.manager().simulateCmdV(
            expectedTargetApplication: nil,
            targetActivatedDuringDelivery: false,
            selectionRestoredDuringDelivery: false
        )
        XCTAssertTrue(posted)
        XCTAssertEqual(probe.events, ["target", "secure", "modifiers", "post"])
    }

    @MainActor
    func testPasteShortcutSettlesThenRechecksTargetAfterActivationOrSelectionRestore() async {
        for (activated, restored) in [(true, false), (false, true)] {
            let probe = DispatchProbe()
            let posted = await probe.manager().simulateCmdV(
                expectedTargetApplication: nil,
                targetActivatedDuringDelivery: activated,
                selectionRestoredDuringDelivery: restored
            )
            XCTAssertTrue(posted)
            XCTAssertEqual(
                probe.events,
                ["target", "secure", "sleep 50ms", "secure", "modifiers", "target", "secure", "post"],
                "activated=\(activated) restored=\(restored)"
            )
        }
    }

    @MainActor
    func testPasteShortcutIsNotPostedWhenTargetChangesWhileSettling() async {
        let probe = DispatchProbe()
        probe.duringSleep = { probe.targetIsCurrent = false }
        let manager = probe.manager()
        let posted = await manager.simulateCmdV(
            expectedTargetApplication: nil,
            targetActivatedDuringDelivery: true,
            selectionRestoredDuringDelivery: false
        )
        XCTAssertFalse(posted)
        XCTAssertFalse(probe.events.contains("post"))
        XCTAssertEqual(manager.lastDeliveryFailure, .targetActivationFailed)
    }

    @MainActor
    func testPasteShortcutIsNotPostedWhenSecureInputTurnsOnWhileSettling() async {
        let probe = DispatchProbe()
        probe.duringSleep = { probe.secureInputActive = true }
        let manager = probe.manager()
        let posted = await manager.simulateCmdV(
            expectedTargetApplication: nil,
            targetActivatedDuringDelivery: true,
            selectionRestoredDuringDelivery: false
        )
        XCTAssertFalse(posted)
        XCTAssertFalse(probe.events.contains("post"))
        XCTAssertEqual(manager.lastDeliveryFailure, .secureInputActive)
    }

    @MainActor
    func testWaitingForHeldModifiersRechecksAnAlreadyFrontmostTargetBeforePosting() async {
        let probe = DispatchProbe()
        probe.blockingFlags = .maskShift
        probe.duringSleep = { probe.blockingFlags = [] }
        let posted = await probe.manager().simulateCmdV(
            expectedTargetApplication: nil,
            targetActivatedDuringDelivery: false,
            selectionRestoredDuringDelivery: false
        )
        XCTAssertTrue(posted)
        XCTAssertEqual(
            probe.events,
            ["target", "secure", "modifiers", "sleep 50ms", "modifiers", "target", "secure", "post"]
        )

        let lost = DispatchProbe()
        lost.blockingFlags = .maskShift
        lost.duringSleep = { lost.blockingFlags = []; lost.targetIsCurrent = false }
        let manager = lost.manager()
        let postedAfterLoss = await manager.simulateCmdV(
            expectedTargetApplication: nil,
            targetActivatedDuringDelivery: false,
            selectionRestoredDuringDelivery: false
        )
        XCTAssertFalse(postedAfterLoss)
        XCTAssertFalse(lost.events.contains("post"))
        XCTAssertEqual(manager.lastDeliveryFailure, .targetActivationFailed)
    }

    @MainActor
    func testPasteShortcutIsNotPostedWithoutACurrentTargetOrUnderSecureInput() async {
        let noTarget = DispatchProbe()
        noTarget.targetIsCurrent = false
        let noTargetManager = noTarget.manager()
        let postedWithoutTarget = await noTargetManager.simulateCmdV(
            expectedTargetApplication: nil,
            targetActivatedDuringDelivery: false,
            selectionRestoredDuringDelivery: false
        )
        XCTAssertFalse(postedWithoutTarget)
        XCTAssertEqual(noTarget.events, ["target"])
        XCTAssertEqual(noTargetManager.lastDeliveryFailure, .noFrontmostTarget)

        let secure = DispatchProbe()
        secure.secureInputActive = true
        let secureManager = secure.manager()
        let postedUnderSecureInput = await secureManager.simulateCmdV(
            expectedTargetApplication: nil,
            targetActivatedDuringDelivery: false,
            selectionRestoredDuringDelivery: false
        )
        XCTAssertFalse(postedUnderSecureInput)
        XCTAssertEqual(secure.events, ["target", "secure"])
        XCTAssertEqual(secureManager.lastDeliveryFailure, .secureInputActive)
    }

    // MARK: AX attempt → keyboard fallback

    /// Runs the AX write against a described field, then the ⌘V step of the
    /// same delivery, and returns what the dispatch path did.
    @MainActor
    private func dispatchEventsAfterAccessibilityWrite(
        selectedTextSettable: Bool,
        restoreSelectedRange: CFRange? = nil,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async -> (writes: [String], dispatch: [String]) {
        let probe = DispatchProbe()
        let manager = probe.manager()
        var writes: [String] = []
        manager.accessibilityWriteHooks = .init(
            isSettable: { _, attribute in
                attribute == kAXSelectedTextAttribute as String ? selectedTextSettable : true
            },
            // The app reports success and applies nothing: an ignored write.
            set: { _, attribute in writes.append(attribute); return .success }
        )
        let wrote = manager.attemptAccessibilityWrite(
            "hello",
            into: AXUIElementCreateSystemWide(),
            fieldValue: "draft ",
            fieldSelectedRange: CFRange(location: 6, length: 0),
            restoreSelectedRange: restoreSelectedRange
        )
        XCTAssertTrue(wrote, file: file, line: line)
        let posted = await manager.postPasteShortcutForCurrentDelivery(expectedTargetApplication: nil)
        XCTAssertTrue(posted, file: file, line: line)
        return (writes, probe.events)
    }

    @MainActor
    func testKeyboardFallbackSettlesAfterAnAccessibilityValueWriteMovedTheCaret() async {
        // Ordinary dictation, no selection transform: the field only takes a
        // whole-value write, which then places the caret over AX.
        let result = await dispatchEventsAfterAccessibilityWrite(selectedTextSettable: false)
        XCTAssertEqual(result.writes, [
            kAXValueAttribute as String,
            kAXSelectedTextRangeAttribute as String,
            kAXVisibleCharacterRangeAttribute as String,
        ])
        XCTAssertEqual(
            result.dispatch,
            ["target", "secure", "sleep 50ms", "secure", "modifiers", "target", "secure", "post"]
        )
    }

    @MainActor
    func testKeyboardFallbackSettlesAfterAnAccessibilityWriteRestoredASelection() async {
        let result = await dispatchEventsAfterAccessibilityWrite(
            selectedTextSettable: true,
            restoreSelectedRange: CFRange(location: 0, length: 5)
        )
        XCTAssertEqual(result.writes, [
            kAXSelectedTextRangeAttribute as String,
            kAXSelectedTextAttribute as String,
        ])
        XCTAssertTrue(result.dispatch.contains("sleep 50ms"))
    }

    @MainActor
    func testKeyboardFallbackDoesNotPauseAfterAnAccessibilityWriteThatLeftTheSelectionAlone() async {
        let result = await dispatchEventsAfterAccessibilityWrite(selectedTextSettable: true)
        XCTAssertEqual(result.writes, [kAXSelectedTextAttribute as String])
        XCTAssertEqual(result.dispatch, ["target", "secure", "modifiers", "post"])
    }

    // MARK: AX-write strategy learning

    /// Classifies a real readback the way `verifyDelivery` does and feeds the
    /// result to the strategy memory, as one delivery whose AX write was
    /// ignored and whose keyboard input then read back as `current`.
    private func recordDeliveryWithIgnoredAccessibilityWrite(
        in memory: inout DeliveryStrategyMemory,
        key: DeliveryStrategyMemory.Key?,
        fieldBefore baseline: String,
        fieldAfterKeyboardInput current: String?,
        inserted: String = "hello"
    ) {
        let evidence = current.map {
            DeliveryEvidence.classify(
                baseline: baseline, expected: baseline + inserted, current: $0, inserted: inserted
            )
        }
        let observation = PasteManager.keyboardPathObservation(
            learnsAXStrategy: true,
            accessibilityWriteIgnored: true,
            accessibilityWriteSkipped: false,
            keyboardReadback: PasteManager.keyboardReadback(from: evidence, afterKeyboardInput: true),
            // ⌘V posted and the target kept the foreground: the delivery is
            // reported as dispatched whatever the readback showed.
            delivered: true
        )
        if let observation { memory.record(observation, for: key) }
    }

    func testKeyboardInputThatLeavesTheFieldUnchangedNeverTeachesSkippingTheAccessibilityWrite() {
        var memory = DeliveryStrategyMemory()
        let key = DeliveryStrategyMemory.Key(bundleID: "com.example.editor")
        for _ in 0..<5 {
            recordDeliveryWithIgnoredAccessibilityWrite(
                in: &memory, key: key, fieldBefore: "draft ", fieldAfterKeyboardInput: "draft "
            )
            XCTAssertTrue(memory.shouldAttemptAccessibilityWrite(for: key))
        }
    }

    func testTrustedButUnreadDispatchNeverTeachesSkippingTheAccessibilityWrite() {
        var memory = DeliveryStrategyMemory()
        let key = DeliveryStrategyMemory.Key(bundleID: "com.example.editor")
        for _ in 0..<5 {
            // Unreadable afterwards, then changed without showing the text.
            recordDeliveryWithIgnoredAccessibilityWrite(
                in: &memory, key: key, fieldBefore: "draft ", fieldAfterKeyboardInput: nil
            )
            recordDeliveryWithIgnoredAccessibilityWrite(
                in: &memory, key: key, fieldBefore: "draft ", fieldAfterKeyboardInput: "something else"
            )
            XCTAssertTrue(memory.shouldAttemptAccessibilityWrite(for: key))
        }
    }

    func testConfirmedKeyboardInsertionTeachesSkippingAndAnUnchangedFieldRevokesIt() {
        var memory = DeliveryStrategyMemory()
        let key = DeliveryStrategyMemory.Key(bundleID: "com.example.editor")
        for _ in 0..<2 {
            recordDeliveryWithIgnoredAccessibilityWrite(
                in: &memory, key: key, fieldBefore: "draft ", fieldAfterKeyboardInput: "draft hello"
            )
        }
        XCTAssertFalse(memory.shouldAttemptAccessibilityWrite(for: key))

        // A skipped delivery whose ⌘V left a readable field unchanged, though
        // it was still reported as dispatched.
        let unchanged = DeliveryEvidence.classify(
            baseline: "other field", expected: "other fieldhello", current: "other field", inserted: "hello"
        )
        let observation = PasteManager.keyboardPathObservation(
            learnsAXStrategy: true,
            accessibilityWriteIgnored: false,
            accessibilityWriteSkipped: true,
            keyboardReadback: PasteManager.keyboardReadback(from: unchanged, afterKeyboardInput: true),
            delivered: true
        )
        XCTAssertEqual(observation, .keyboardInsertionNotConfirmed)
        memory.record(.keyboardInsertionNotConfirmed, for: key)
        XCTAssertTrue(memory.shouldAttemptAccessibilityWrite(for: key))
    }

    func testKeyboardPathObservationRequiresReadbackEvidence() {
        func observe(
            learns: Bool = true, ignored: Bool = false, skipped: Bool = false,
            readback: PasteManager.KeyboardReadback?, delivered: Bool = true
        ) -> DeliveryStrategyMemory.Observation? {
            PasteManager.keyboardPathObservation(
                learnsAXStrategy: learns, accessibilityWriteIgnored: ignored,
                accessibilityWriteSkipped: skipped, keyboardReadback: readback, delivered: delivered
            )
        }
        XCTAssertEqual(observe(ignored: true, readback: .landed), .accessibilityWriteIgnored)
        XCTAssertNil(observe(ignored: true, readback: nil), "A trusted dispatch is not evidence")
        XCTAssertEqual(observe(ignored: true, readback: .unchanged), .keyboardInsertionNotConfirmed)
        XCTAssertNil(observe(ignored: true, readback: nil, delivered: false))
        XCTAssertEqual(observe(skipped: true, readback: .unchanged), .keyboardInsertionNotConfirmed)
        XCTAssertEqual(observe(skipped: true, readback: nil, delivered: false), .keyboardInsertionNotConfirmed)
        XCTAssertNil(observe(skipped: true, readback: .landed))
        XCTAssertNil(observe(skipped: true, readback: nil))
        XCTAssertNil(observe(readback: .unchanged), "Nothing to learn when the AX write was neither tried nor skipped")
        XCTAssertNil(observe(learns: false, ignored: true, readback: .landed))
    }

    func testOnlyReadbackAfterKeyboardInputIsKeyboardEvidence() {
        XCTAssertEqual(PasteManager.keyboardReadback(from: .landed, afterKeyboardInput: true), .landed)
        XCTAssertEqual(PasteManager.keyboardReadback(from: .unchanged, afterKeyboardInput: true), .unchanged)
        XCTAssertNil(PasteManager.keyboardReadback(from: .changedWithoutText, afterKeyboardInput: true))
        XCTAssertNil(PasteManager.keyboardReadback(from: nil, afterKeyboardInput: true))
        XCTAssertNil(PasteManager.keyboardReadback(from: .landed, afterKeyboardInput: false))
        XCTAssertNil(PasteManager.keyboardReadback(from: .unchanged, afterKeyboardInput: false))
    }

    func testMissingReadbackIsNamedByWhyItIsMissing() {
        // Terminals, Electron editors, Codex: the profile never reads back.
        XCTAssertEqual(PasteManager.missingReadbackReason(
            readbackExpected: false, hadAdvisorySnapshot: false, isSelfTargeting: false
        ), .targetBypassesReadback)
        // A readback was expected and the focused element exposed no text.
        XCTAssertEqual(PasteManager.missingReadbackReason(
            readbackExpected: true, hadAdvisorySnapshot: false, isSelfTargeting: false
        ), .noReadableElement)
        // Gmail, Docs, LinkedIn: a read-only snapshot existed, so the paste
        // could have been confirmed and was not.
        XCTAssertEqual(PasteManager.missingReadbackReason(
            readbackExpected: false, hadAdvisorySnapshot: true, isSelfTargeting: false
        ), .advisoryReadbackUnconfirmed)
    }

    func testDictationIntoResonantsOwnWindowIsNamedSelfTarget() {
        // Resonant never reads its own window back, so readback is never
        // expected there. That must not land in the terminal/Electron bucket.
        let reason = PasteManager.missingReadbackReason(
            readbackExpected: false, hadAdvisorySnapshot: false, isSelfTargeting: true
        )
        XCTAssertEqual(reason, .selfTarget)
        XCTAssertEqual(reason.rawValue, "self_target")
        XCTAssertNotEqual(reason, .targetBypassesReadback)

        // Settings or any other Resonant window with no field focused: ⌘V
        // may have gone nowhere, so the user is told and reminded.
        let outcome = PasteManager.DeliveryOutcome(delivered: true, receipt: nil, unconfirmedReason: reason)
        XCTAssertEqual(outcome.verification, .unverified)
        XCTAssertTrue(outcome.verification.needsRecovery)
        XCTAssertFalse(outcome.verification.completesRecoveryPaste)
    }

    func testRepeatedDispatchesWithNoReadableFieldStayUnverifiedAndKeepTheirReminder() {
        // Focus on an element that exposes no text: three dispatches in a
        // row, none of which is known to have inserted anything.
        for attempt in 1...3 {
            let reason = PasteManager.missingReadbackReason(
                readbackExpected: true, hadAdvisorySnapshot: false, isSelfTargeting: false
            )
            let outcome = PasteManager.DeliveryOutcome(delivered: true, receipt: nil, unconfirmedReason: reason)
            XCTAssertEqual(outcome.verification, .unverified, "attempt \(attempt)")
            XCTAssertTrue(outcome.verification.needsRecovery, "attempt \(attempt)")
            XCTAssertFalse(outcome.verification.completesRecoveryPaste, "attempt \(attempt)")
        }
    }

    func testPasteVerificationDelayExperimentVariantsOnlyReduceDelay() {
        XCTAssertEqual(
            PasteManager.adjustedVerificationDelayMilliseconds(
                baseMilliseconds: 120,
                variant: "control"
            ),
            120
        )
        XCTAssertEqual(
            PasteManager.adjustedVerificationDelayMilliseconds(
                baseMilliseconds: 120,
                variant: "short_80ms"
            ),
            80
        )
        XCTAssertEqual(
            PasteManager.adjustedVerificationDelayMilliseconds(
                baseMilliseconds: 120,
                variant: "short_60ms"
            ),
            60
        )
        XCTAssertEqual(
            PasteManager.adjustedVerificationDelayMilliseconds(
                baseMilliseconds: 120,
                variant: "aggressive_40ms"
            ),
            40
        )
        XCTAssertEqual(
            PasteManager.adjustedVerificationDelayMilliseconds(
                baseMilliseconds: 120,
                variant: "no_wait"
            ),
            0
        )
        XCTAssertEqual(
            PasteManager.adjustedVerificationDelayMilliseconds(
                baseMilliseconds: 40,
                variant: "short_80ms"
            ),
            40
        )
    }

    @MainActor
    func testCopyIfEnabledLeavesClipboardUntouchedWhenDisabled() {
        let pasteboard = NSPasteboard.general
        let snapshot = snapshotPasteboard(pasteboard)
        defer { restorePasteboard(snapshot, to: pasteboard) }

        pasteboard.clearContents()
        pasteboard.setString("keep existing", forType: .string)

        let manager = PasteManager()
        XCTAssertFalse(manager.copyIfEnabled(text: "new dictation", isEnabled: false))
        XCTAssertEqual(pasteboard.string(forType: .string), "keep existing")
    }

    @MainActor
    func testCopyIfEnabledWritesClipboardWhenEnabled() {
        let pasteboard = NSPasteboard.general
        let snapshot = snapshotPasteboard(pasteboard)
        defer { restorePasteboard(snapshot, to: pasteboard) }

        let manager = PasteManager()
        XCTAssertTrue(manager.copyIfEnabled(text: "new dictation", isEnabled: true))
        XCTAssertEqual(pasteboard.string(forType: .string), "new dictation")
    }

    @MainActor
    func testTransientMarkerDetectionUsesPasteboardItemTypes() {
        let pasteboard = NSPasteboard.general
        let snapshot = snapshotPasteboard(pasteboard)
        defer { restorePasteboard(snapshot, to: pasteboard) }

        pasteboard.clearContents()
        pasteboard.setString("dictation", forType: .string)
        XCTAssertFalse(PasteManager.hasTransientPasteboardMarker(pasteboard))

        pasteboard.setData(Data(), forType: PasteManager.transientType)
        XCTAssertTrue(PasteManager.hasTransientPasteboardMarker(pasteboard))
    }

    func testHTMLFromMarkdownLinksPreservesParagraphBreaks() {
        let html = PasteManager.htmlFromMarkdownLinks(
            """
            Hello team,

            Thanks for the update.

            Sent with [Resonant](https://onresonant.com)
            """
        )

        XCTAssertEqual(
            html,
            "<html><head><meta charset=\"utf-8\"><style>body{margin:0}.resonant-paste{font:inherit;font-family:inherit;font-size:inherit;color:inherit}.resonant-paste a{font:inherit;font-family:inherit;font-size:inherit;color:#0000EE;text-decoration:underline}</style></head><body><span class=\"resonant-paste\">Hello team,<br><br>Thanks for the update.<br><br>Sent with <a href=\"https://onresonant.com\">Resonant</a></span></body></html>"
        )
    }

    func testHTMLFromMarkdownLinksEscapesPlainTextAndURLAttributes() {
        let html = PasteManager.htmlFromMarkdownLinks(
            "5 < 6 & docs: [Open \"Docs\"](https://example.com?a=1&b=2)"
        )

        XCTAssertEqual(
            html,
            "<html><head><meta charset=\"utf-8\"><style>body{margin:0}.resonant-paste{font:inherit;font-family:inherit;font-size:inherit;color:inherit}.resonant-paste a{font:inherit;font-family:inherit;font-size:inherit;color:#0000EE;text-decoration:underline}</style></head><body><span class=\"resonant-paste\">5 &lt; 6 &amp; docs: <a href=\"https://example.com?a=1&amp;b=2\">Open &quot;Docs&quot;</a></span></body></html>"
        )
    }

    func testAdjustTextForInsertionContextPreservesCapitalizationAfterProseWord() {
        // After a regular word, preserve the model's capitalization
        // so consecutive dictations don't force-lowercase new sentences.
        XCTAssertEqual(
            PasteManager.adjustTextForInsertionContext(
                "World",
                textBeforeCursor: "Hello ",
                continuesFromOurInsertion: true
            ),
            "World"
        )
    }

    func testAdjustTextForInsertionContextAddsSpaceAndPreservesCapitalizationWhenContinuingProse() {
        XCTAssertEqual(
            PasteManager.adjustTextForInsertionContext(
                "World",
                textBeforeCursor: "Hello",
                continuesFromOurInsertion: true
            ),
            " World"
        )
    }

    func testAdjustTextForInsertionContextLowercasesAfterComma() {
        XCTAssertEqual(
            PasteManager.adjustTextForInsertionContext(
                "World",
                textBeforeCursor: "Hello, ",
                continuesFromOurInsertion: true
            ),
            "world"
        )
    }

    func testAdjustTextForInsertionContextCapitalizesAfterNewline() {
        XCTAssertEqual(
            PasteManager.adjustTextForInsertionContext(
                "hello",
                textBeforeCursor: "Previous line.\n",
                continuesFromOurInsertion: true
            ),
            "Hello"
        )
    }

    func testAdjustTextForInsertionContextCapitalizesAfterNewlineWithoutPeriod() {
        XCTAssertEqual(
            PasteManager.adjustTextForInsertionContext(
                "hello",
                textBeforeCursor: "Some text\n",
                continuesFromOurInsertion: true
            ),
            "Hello"
        )
    }

    func testAdjustTextForInsertionContextCapitalizesAfterSentenceBoundary() {
        XCTAssertEqual(
            PasteManager.adjustTextForInsertionContext(
                "world",
                textBeforeCursor: "Hello. ",
                continuesFromOurInsertion: true
            ),
            "World"
        )
    }

    func testAdjustTextForInsertionContextCapitalizesAfterQuotedSentenceBoundary() {
        XCTAssertEqual(
            PasteManager.adjustTextForInsertionContext(
                "world",
                textBeforeCursor: "Hello.\" ",
                continuesFromOurInsertion: true
            ),
            "World"
        )
    }

    func testAdjustTextForInsertionContextCapitalizesAtFieldStart() {
        XCTAssertEqual(
            PasteManager.adjustTextForInsertionContext(
                "hello",
                textBeforeCursor: nil,
                continuesFromOurInsertion: true
            ),
            "Hello"
        )
    }

    func testAdjustTextForInsertionContextIgnoresFormattingOnlyCursorContext() {
        XCTAssertEqual(
            PasteManager.adjustTextForInsertionContext(
                "hello",
                textBeforeCursor: "\u{200B}",
                continuesFromOurInsertion: true
            ),
            "Hello"
        )
    }

    func testAdjustTextForInsertionContextPreservesExistingSpaceBeforeFormattingMarker() {
        XCTAssertEqual(
            PasteManager.adjustTextForInsertionContext(
                "World",
                textBeforeCursor: "Hello \u{200B}",
                continuesFromOurInsertion: true
            ),
            "World"
        )
    }

    func testAdjustTextForInsertionContextAddsSpaceAfterProseBeforeFormattingMarker() {
        XCTAssertEqual(
            PasteManager.adjustTextForInsertionContext(
                "World",
                textBeforeCursor: "Hello\u{200B}",
                continuesFromOurInsertion: true
            ),
            " World"
        )
    }

    func testAdjustTextForInsertionContextSkipsSpacePrependWhenNotContinuingFromOurInsertion() {
        // Rich text editors return AX content that doesn't reliably reflect the
        // caret. When we can't verify we're continuing from our own dictation,
        // pass the model output through unchanged.
        XCTAssertEqual(
            PasteManager.adjustTextForInsertionContext(
                "World",
                textBeforeCursor: "Hello",
                continuesFromOurInsertion: false
            ),
            "World"
        )
    }

    func testAdjustTextForInsertionContextSkipsLowercaseWhenNotContinuingFromOurInsertion() {
        // Signature like "Best," in a browser contenteditable should not
        // trigger lowercasing of the user's dictated sentence.
        XCTAssertEqual(
            PasteManager.adjustTextForInsertionContext(
                "Hello team",
                textBeforeCursor: "Best,",
                continuesFromOurInsertion: false
            ),
            "Hello team"
        )
    }

    func testAdjustTextForInsertionContextStillCapitalizesAtFieldStartEvenWhenNotContinuing() {
        // Capitalize-at-field-start is the model's default and safe to apply
        // regardless of continuation status.
        XCTAssertEqual(
            PasteManager.adjustTextForInsertionContext(
                "hello",
                textBeforeCursor: nil,
                continuesFromOurInsertion: false
            ),
            "Hello"
        )
    }

    @MainActor
    func testCopyIfEnabledWritesHTMLForMarkdownLinksWithoutRTF() throws {
        let pasteboard = NSPasteboard.general
        let snapshot = snapshotPasteboard(pasteboard)
        defer { restorePasteboard(snapshot, to: pasteboard) }

        let manager = PasteManager()
        XCTAssertTrue(
            manager.copyIfEnabled(
                text: """
                Hello team,

                Sent with [Resonant](https://onresonant.com)
                """,
                isEnabled: true
            )
        )

        let item = try XCTUnwrap(pasteboard.pasteboardItems?.first)
        XCTAssertNotNil(item.data(forType: .html))
        XCTAssertNil(item.data(forType: .rtf))

        XCTAssertEqual(
            item.string(forType: .string),
            """
            Hello team,

            Sent with Resonant
            """
        )
    }

    @MainActor
    func testCopyIfEnabledWritesPlainTextOnlyForMultilinePlainText() throws {
        let pasteboard = NSPasteboard.general
        let snapshot = snapshotPasteboard(pasteboard)
        defer { restorePasteboard(snapshot, to: pasteboard) }

        let manager = PasteManager()
        XCTAssertTrue(
            manager.copyIfEnabled(
                text: """
                Hello team,

                Thanks for the update.
                """,
                isEnabled: true
            )
        )

        let item = try XCTUnwrap(pasteboard.pasteboardItems?.first)
        XCTAssertNil(item.data(forType: .html))
        XCTAssertNil(item.data(forType: .rtf))
        XCTAssertEqual(
            item.string(forType: .string),
            """
            Hello team,

            Thanks for the update.
            """
        )
    }

    func testSettableFieldsStillAllowAXValueInsertion() {
        XCTAssertTrue(
            PasteManager.shouldAttemptAXValueInsertion(
                role: kAXTextFieldRole,
                isValueSettable: true,
                currentValue: "Existing text"
            )
        )
    }

    func testNonSettableEmptyTextAreaStillAllowsAXValueInsertion() {
        XCTAssertTrue(
            PasteManager.shouldAttemptAXValueInsertion(
                role: kAXTextAreaRole,
                isValueSettable: false,
                currentValue: "   "
            )
        )
    }

    func testNonSettablePlaceholderBackedTextAreaFallsBackToKeyboardPaste() {
        XCTAssertFalse(
            PasteManager.shouldAttemptAXValueInsertion(
                role: kAXTextAreaRole,
                isValueSettable: false,
                currentValue: "",
                placeholderValue: "Write a message..."
            )
        )
    }

    func testNonSettablePopulatedTextAreaFallsBackToKeyboardPaste() {
        XCTAssertFalse(
            PasteManager.shouldAttemptAXValueInsertion(
                role: kAXTextAreaRole,
                isValueSettable: false,
                currentValue: "Type a message"
            )
        )
    }

    func testBypassedTargetsSkipKeyboardSelectionRestore() {
        XCTAssertFalse(
            PasteManager.shouldRestoreSelectionRangeForKeyboardDelivery(
                containsMarkdownLinks: false,
                bypassesAXValueInsertion: true,
                selectedRange: SelectionRange(location: 12, length: 5)
            )
        )
    }

    func testMarkdownLinkPastesRestoreSelectionBeforeKeyboardDelivery() {
        XCTAssertTrue(
            PasteManager.shouldRestoreSelectionRangeForKeyboardDelivery(
                containsMarkdownLinks: true,
                bypassesAXValueInsertion: false,
                selectedRange: SelectionRange(location: 4, length: 3)
            )
        )
    }

    func testAXInsertionPathSkipsKeyboardSelectionRestore() {
        XCTAssertFalse(
            PasteManager.shouldRestoreSelectionRangeForKeyboardDelivery(
                containsMarkdownLinks: false,
                bypassesAXValueInsertion: false,
                selectedRange: SelectionRange(location: 8, length: 2)
            )
        )
    }

    func testZeroLengthSelectionSkipsKeyboardSelectionRestore() {
        XCTAssertFalse(
            PasteManager.shouldRestoreSelectionRangeForKeyboardDelivery(
                containsMarkdownLinks: false,
                bypassesAXValueInsertion: true,
                selectedRange: SelectionRange(location: 8, length: 0)
            )
        )
    }

    func testExplicitVerifiedKeyboardTargetsCaptureVerificationSnapshotEvenWhenBypassingAXInsertion() {
        XCTAssertTrue(
            PasteManager.shouldCaptureVerificationSnapshot(
                bypassesAXValueInsertion: true,
                requiresVerifiedKeyboardDelivery: true,
                isSelfTargeting: false
            )
        )
    }

    func testGenericAXBypassTargetsSkipVerificationSnapshot() {
        XCTAssertFalse(
            PasteManager.shouldCaptureVerificationSnapshot(
                bypassesAXValueInsertion: true,
                requiresVerifiedKeyboardDelivery: false,
                isSelfTargeting: false
            )
        )
    }

    func testSelfTargetingSkipsVerificationSnapshot() {
        XCTAssertFalse(
            PasteManager.shouldCaptureVerificationSnapshot(
                bypassesAXValueInsertion: false,
                requiresVerifiedKeyboardDelivery: true,
                isSelfTargeting: true
            )
        )
    }

    func testReadableAXBypassTargetStillCapturesCorrectionReceiptSnapshot() {
        XCTAssertTrue(
            PasteManager.shouldCaptureCorrectionReceiptSnapshot(
                bypassesCorrectionReadback: false,
                isSelfTargeting: false
            )
        )
        XCTAssertFalse(
            PasteManager.shouldCaptureCorrectionReceiptSnapshot(
                bypassesCorrectionReadback: true,
                isSelfTargeting: false
            )
        )
        XCTAssertFalse(
            PasteManager.shouldCaptureCorrectionReceiptSnapshot(
                bypassesCorrectionReadback: false,
                isSelfTargeting: true
            )
        )
    }

    func testBlockingSyntheticInputModifierFlagsIncludePasteMutatingModifiers() {
        let blocking = PasteManager.blockingSyntheticInputModifierFlags(
            from: [
                .maskCommand,
                .maskShift,
                .maskAlternate,
                .maskControl,
                .maskSecondaryFn,
                .maskAlphaShift
            ]
        )

        XCTAssertTrue(blocking.contains(.maskCommand))
        XCTAssertTrue(blocking.contains(.maskShift))
        XCTAssertTrue(blocking.contains(.maskAlternate))
        XCTAssertTrue(blocking.contains(.maskControl))
        XCTAssertTrue(blocking.contains(.maskSecondaryFn))
        XCTAssertFalse(blocking.contains(.maskAlphaShift))
    }

    func testBlockingSyntheticInputModifierFlagsIgnoreNonMutatingFlags() {
        XCTAssertTrue(
            PasteManager.blockingSyntheticInputModifierFlags(from: []).isEmpty
        )
        XCTAssertTrue(
            PasteManager.blockingSyntheticInputModifierFlags(from: [.maskAlphaShift]).isEmpty
        )
    }

    func testPasteDeliveryModeControlsAccessibilityAttempt() {
        XCTAssertTrue(
            PasteManager.shouldAttemptAccessibilityDelivery(
                deliveryMode: .automatic,
                bypassesAXValueInsertion: false,
                containsMarkdownLinks: false
            )
        )
        XCTAssertFalse(
            PasteManager.shouldAttemptAccessibilityDelivery(
                deliveryMode: .automatic,
                bypassesAXValueInsertion: true,
                containsMarkdownLinks: false
            )
        )
        XCTAssertFalse(
            PasteManager.shouldAttemptAccessibilityDelivery(
                deliveryMode: .automatic,
                bypassesAXValueInsertion: false,
                containsMarkdownLinks: true
            )
        )
        XCTAssertTrue(
            PasteManager.shouldAttemptAccessibilityDelivery(
                deliveryMode: .accessibility,
                bypassesAXValueInsertion: true,
                containsMarkdownLinks: true
            )
        )
        XCTAssertFalse(
            PasteManager.shouldAttemptAccessibilityDelivery(
                deliveryMode: .clipboard,
                bypassesAXValueInsertion: false,
                containsMarkdownLinks: false
            )
        )
    }

    func testPasteDeliveryModeControlsDirectTyping() {
        XCTAssertTrue(
            PasteManager.shouldUseDirectTyping(
                deliveryMode: .automatic,
                targetPrefersDirectTyping: true,
                containsMarkdownLinks: false
            )
        )
        XCTAssertFalse(
            PasteManager.shouldUseDirectTyping(
                deliveryMode: .automatic,
                targetPrefersDirectTyping: true,
                containsMarkdownLinks: true
            )
        )
        XCTAssertTrue(
            PasteManager.shouldUseDirectTyping(
                deliveryMode: .directTyping,
                targetPrefersDirectTyping: false,
                containsMarkdownLinks: true
            )
        )
        XCTAssertFalse(
            PasteManager.shouldUseDirectTyping(
                deliveryMode: .clipboard,
                targetPrefersDirectTyping: true,
                containsMarkdownLinks: false
            )
        )
    }

    func testUTF16InsertionAnchorExtractsTargetObservedSelectionReplacement() throws {
        let baseline = "Before wurld after"
        let replacementRange = (baseline as NSString).range(of: "wurld")

        let insertion = try XCTUnwrap(PasteManager.makeUTF16InsertionAnchor(
            baselineValue: baseline,
            selectedRange: SelectionRange(
                location: replacementRange.location,
                length: replacementRange.length
            ),
            postDeliveryValue: "Before world after"
        ))

        XCTAssertEqual(insertion.anchor.prefixUTF16Length, 7)
        XCTAssertEqual(insertion.anchor.suffixUTF16Length, 6)
        XCTAssertTrue(insertion.anchor.hasClosedBoundaries)
        XCTAssertEqual(insertion.targetObservedInsertedText, "world")
        XCTAssertEqual(
            PasteManager.anchoredInsertedRegion(
                in: "Before World after",
                anchor: insertion.anchor
            ),
            "World"
        )
    }

    func testUTF16InsertionAnchorHandlesMultiUnitUnicodeSelection() throws {
        let baseline = "A😀B"
        let replacementRange = (baseline as NSString).range(of: "😀")
        XCTAssertEqual(replacementRange.length, 2)

        let insertion = try XCTUnwrap(PasteManager.makeUTF16InsertionAnchor(
            baselineValue: baseline,
            selectedRange: SelectionRange(
                location: replacementRange.location,
                length: replacementRange.length
            ),
            postDeliveryValue: "A🎙️B"
        ))

        XCTAssertEqual(insertion.anchor.prefixUTF16Length, 1)
        XCTAssertEqual(insertion.anchor.suffixUTF16Length, 1)
        XCTAssertEqual(insertion.targetObservedInsertedText, "🎙️")
        XCTAssertEqual(
            PasteManager.anchoredInsertedRegion(
                in: "A🎤B",
                anchor: insertion.anchor
            ),
            "🎤"
        )
    }

    func testUTF16InsertionAnchorRejectsChangedSurroundingContext() throws {
        let insertion = try XCTUnwrap(PasteManager.makeUTF16InsertionAnchor(
            baselineValue: "prefix suffix",
            selectedRange: SelectionRange(location: 7, length: 0),
            postDeliveryValue: "prefix inserted suffix"
        ))

        XCTAssertNil(PasteManager.anchoredInsertedRegion(
            in: "changed inserted suffix",
            anchor: insertion.anchor
        ))
        XCTAssertNil(PasteManager.anchoredInsertedRegion(
            in: "prefix inserted changed",
            anchor: insertion.anchor
        ))
    }

    func testDeliveryAttributionCarriesCompleteAnchorAndNoSurroundingText() throws {
        let baseline = "Before old after"
        let replacedNSRange = (baseline as NSString).range(of: "old")
        let insertion = try XCTUnwrap(PasteManager.makeUTF16InsertionAnchor(
            baselineValue: baseline,
            selectedRange: SelectionRange(
                location: replacedNSRange.location,
                length: replacedNSRange.length
            ),
            postDeliveryValue: "Before new after"
        ))
        let fingerprint = ContextTargetFingerprint(
            role: kAXTextFieldRole,
            subrole: "AXSearchField",
            isSensitiveInput: false,
            identifierToken: "field-id",
            titleToken: "title",
            descriptionToken: "description",
            placeholderToken: "placeholder",
            helpToken: "help",
            frameBucket: "0:1:2:3",
            selectedRangeBucket: "4:0"
        )

        let attribution = try XCTUnwrap(PasteManager.makeDeliveryAttribution(
            targetProcessIdentifier: 88,
            targetBundleIdentifier: "com.example.app",
            targetFingerprint: fingerprint,
            anchor: insertion.anchor,
            preDeliveryFieldUTF16Length: (baseline as NSString).length
        ))

        XCTAssertEqual(attribution.targetProcessIdentifier, 88)
        XCTAssertEqual(attribution.targetBundleIdentifier, "com.example.app")
        XCTAssertEqual(attribution.isSensitiveInput, false)
        XCTAssertEqual(attribution.targetFingerprint, fingerprint)
        XCTAssertEqual(attribution.anchor, insertion.anchor)
        XCTAssertEqual(attribution.anchor.replacedRange, SelectionRange(
            location: replacedNSRange.location,
            length: replacedNSRange.length
        ))
        XCTAssertEqual(attribution.anchor.prefixUTF16Length, 7)
        XCTAssertEqual(attribution.anchor.suffixUTF16Length, 6)
        XCTAssertEqual(attribution.preDeliveryFieldUTF16Length, 16)
        XCTAssertFalse(attribution.wholeFieldOwned)
        XCTAssertEqual(
            PasteManager.anchoredInsertedRegion(
                in: "Before edited after",
                anchor: attribution.anchor
            ),
            "edited"
        )
    }

    func testDeliveryAttributionMarksOnlyFullReplacementAsWholeFieldOwned() throws {
        let baseline = "replace me"
        let fullReplacement = try XCTUnwrap(PasteManager.makeUTF16InsertionAnchor(
            baselineValue: baseline,
            selectedRange: SelectionRange(
                location: 0,
                length: (baseline as NSString).length
            ),
            postDeliveryValue: "new value"
        ))
        let attribution = try XCTUnwrap(PasteManager.makeDeliveryAttribution(
            targetProcessIdentifier: 9,
            targetBundleIdentifier: "com.example.app",
            targetFingerprint: nil,
            anchor: fullReplacement.anchor,
            preDeliveryFieldUTF16Length: (baseline as NSString).length
        ))

        XCTAssertTrue(attribution.wholeFieldOwned)
        XCTAssertEqual(attribution.anchor.prefixUTF16Length, 0)
        XCTAssertEqual(attribution.anchor.suffixUTF16Length, 0)
        XCTAssertNil(attribution.isSensitiveInput)
    }

    @MainActor
    private func snapshotPasteboard(_ pasteboard: NSPasteboard) -> [[NSPasteboard.PasteboardType: Data]] {
        (pasteboard.pasteboardItems ?? []).map { item in
            Dictionary(uniqueKeysWithValues: item.types.compactMap { type in
                item.data(forType: type).map { (type, $0) }
            })
        }
    }

    @MainActor
    private func restorePasteboard(
        _ snapshot: [[NSPasteboard.PasteboardType: Data]],
        to pasteboard: NSPasteboard
    ) {
        pasteboard.clearContents()
        let items = snapshot.map { dataByType -> NSPasteboardItem in
            let item = NSPasteboardItem()
            for (type, data) in dataByType {
                item.setData(data, forType: type)
            }
            return item
        }

        if !items.isEmpty {
            pasteboard.writeObjects(items)
        }
    }
}
