import AppKit
import Carbon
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

    @MainActor
    func testPasteShortcutAbortsAfterModifierWaitWhenOfficeFocusedFieldLost() async {
        let probe = DispatchProbe()
        probe.blockingFlags = .maskShift
        var hasCurrentField = true
        probe.duringSleep = { [weak probe] in
            guard let probe else { return }
            probe.blockingFlags = []
            hasCurrentField = false
        }
        let manager = probe.manager()
        let posted = await manager.simulateCmdV(
            expectedTargetApplication: nil,
            targetActivatedDuringDelivery: false,
            selectionRestoredDuringDelivery: false,
            preDispatchCheck: { [weak probe] in
                probe?.events.append("preDispatch")
                return SelectionReplacementSafety.focusedFieldStillMatchesCapturedTarget(
                    hasCurrentField: hasCurrentField,
                    hasCapturedField: true,
                    fieldsEqual: hasCurrentField
                )
            }
        )
        XCTAssertFalse(posted)
        XCTAssertFalse(probe.events.contains("post"))
        XCTAssertEqual(
            probe.events,
            ["target", "secure", "modifiers", "sleep 50ms", "modifiers", "target", "secure", "preDispatch"]
        )
        XCTAssertEqual(manager.lastDeliveryFailure, .destinationChanged)
    }

    @MainActor
    func testDirectTypingAbortsAfterModifierWaitWhenOfficeFocusedFieldLostOrChanged() async {
        for (lostFocus, changedField) in [(true, false), (false, true)] {
            let probe = DispatchProbe()
            probe.blockingFlags = .maskShift
            var hasCurrentField = true
            var fieldsEqual = true
            probe.duringSleep = { [weak probe] in
                guard let probe else { return }
                probe.blockingFlags = []
                if lostFocus { hasCurrentField = false }
                if changedField { fieldsEqual = false }
            }
            let manager = probe.manager()
            var postedChunks: [String] = []
            manager.directTypingHooks = .init(
                sleep: { _ in },
                postChunk: { postedChunks.append($0) }
            )
            let typed = await manager.typeText(
                "Replacement",
                bundleID: "com.microsoft.Word",
                targetApplication: nil,
                preDispatchCheck: { [weak probe] in
                    probe?.events.append("preDispatch")
                    return SelectionReplacementSafety.focusedFieldStillMatchesCapturedTarget(
                        hasCurrentField: hasCurrentField,
                        hasCapturedField: true,
                        fieldsEqual: fieldsEqual
                    )
                }
            )
            XCTAssertFalse(typed)
            XCTAssertTrue(postedChunks.isEmpty)
            XCTAssertEqual(
                probe.events,
                ["secure", "modifiers", "sleep 50ms", "modifiers", "target", "target", "secure", "preDispatch"]
            )
            XCTAssertEqual(manager.lastDeliveryFailure, .destinationChanged)
        }
    }

    @MainActor
    func testDirectTypingStopsBetweenChunksWhenOfficeFocusedFieldIsLost() async {
        let probe = DispatchProbe()
        let manager = probe.manager()
        var hasCurrentField = true
        var postedChunks: [String] = []
        manager.directTypingHooks = .init(
            sleep: { _ in hasCurrentField = false },
            postChunk: { postedChunks.append($0) }
        )
        let typed = await manager.typeText(
            "First twenty chars!!Second chunk",
            bundleID: "com.microsoft.Word",
            targetApplication: nil,
            preDispatchCheck: { [weak probe] in
                probe?.events.append("preDispatch")
                return true
            },
            interChunkFocusCheck: { [weak probe] in
                probe?.events.append("interChunk")
                return SelectionReplacementSafety.focusedFieldStillMatchesCapturedTarget(
                    hasCurrentField: hasCurrentField,
                    hasCapturedField: true,
                    fieldsEqual: hasCurrentField
                )
            }
        )
        XCTAssertFalse(typed)
        XCTAssertEqual(postedChunks, ["First twenty chars!!"])
        XCTAssertEqual(manager.lastDeliveryFailure, .partialDelivery)
        XCTAssertEqual(
            probe.events,
            ["secure", "modifiers", "target", "target", "secure", "preDispatch", "target", "interChunk"]
        )
    }

    @MainActor
    func testDirectTypingStopsBetweenChunksOnPhysicalClickEvenWhenFocusedFieldUnchanged() async {
        let probe = DispatchProbe()
        let manager = probe.manager()
        var sawClick = false
        var postedChunks: [String] = []
        manager.directTypingHooks = .init(
            sleep: { _ in sawClick = true },
            postChunk: { postedChunks.append($0) },
            sawUserActivity: { sawClick }
        )
        let typed = await manager.typeText(
            "First twenty chars!!Second chunk",
            bundleID: "com.microsoft.Word",
            targetApplication: nil,
            preDispatchCheck: { [weak probe] in
                probe?.events.append("preDispatch")
                return true
            },
            interChunkFocusCheck: { [weak probe] in
                probe?.events.append("interChunk")
                return SelectionReplacementSafety.focusedFieldStillMatchesCapturedTarget(
                    hasCurrentField: true,
                    hasCapturedField: true,
                    fieldsEqual: true
                )
            }
        )
        XCTAssertFalse(typed)
        XCTAssertEqual(postedChunks, ["First twenty chars!!"])
        XCTAssertEqual(manager.lastDeliveryFailure, .partialDelivery)
        XCTAssertEqual(
            probe.events,
            ["secure", "modifiers", "target", "target", "secure", "preDispatch", "target", "interChunk"]
        )
    }

    func testIsOwnSyntheticDirectTypingEventIgnoresOnlyTaggedKeyDown() {
        XCTAssertTrue(
            PasteManager.isOwnSyntheticDirectTypingEvent(
                eventType: .keyDown,
                cgEventUserData: PasteManager.syntheticDirectTypingEventUserData
            )
        )
        XCTAssertFalse(
            PasteManager.isOwnSyntheticDirectTypingEvent(
                eventType: .keyDown,
                cgEventUserData: 0
            )
        )
        XCTAssertFalse(
            PasteManager.isOwnSyntheticDirectTypingEvent(
                eventType: .keyDown,
                cgEventUserData: nil
            )
        )
        XCTAssertFalse(
            PasteManager.isOwnSyntheticDirectTypingEvent(
                eventType: .leftMouseDown,
                cgEventUserData: PasteManager.syntheticDirectTypingEventUserData
            )
        )
        XCTAssertFalse(
            PasteManager.isOwnSyntheticDirectTypingEvent(
                eventType: .rightMouseDown,
                cgEventUserData: PasteManager.syntheticDirectTypingEventUserData
            )
        )
    }

    @MainActor
    func testDeliverWithOutcomeUsesDeliveryTargetWordContextWhenCallerOmitsTitleAndURL() async {
        let wordTarget = PasteManager.DeliveryTarget(
            application: NSRunningApplication.current,
            window: nil,
            field: nil,
            focus: .editable,
            windowTitle: "Proposal.docx - Microsoft Word - Google Chrome",
            browserURL: "https://word.cloud.microsoft/"
        )
        let manager = PasteManager(pasteOperation: { text, _ in
            PasteManager.DeliveryOutcome(
                delivered: true,
                receipt: nil,
                requestedText: text,
                effectiveInsertedText: text
            )
        })
        let outcome = await manager.deliverWithOutcome(
            text: "Reply text",
            copyToClipboard: false,
            autoPaste: true,
            autoSend: false,
            captureReceipt: false,
            targetApplication: nil,
            windowTitle: nil,
            browserURL: nil,
            deliveryTarget: wordTarget
        )
        XCTAssertTrue(outcome.delivered)
        XCTAssertEqual(manager.lastDeliveryTargetProfile?.kind, .microsoftOfficeApp)
        XCTAssertTrue(manager.lastDeliveryTargetProfile?.bypassesAXValueInsertion ?? false)

        let titleOnlyWordTarget = PasteManager.DeliveryTarget(
            application: nil,
            window: nil,
            field: nil,
            focus: .editable,
            windowTitle: "Proposal.docx - Microsoft Word - Google Chrome",
            browserURL: nil
        )
        let resolvedTitleOnly = PasteManager.resolvedTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: nil,
            browserURL: nil,
            deliveryTarget: titleOnlyWordTarget
        )
        XCTAssertEqual(resolvedTitleOnly.kind, .microsoftOfficeApp)
        XCTAssertTrue(resolvedTitleOnly.bypassesAXValueInsertion)

        let resolvedExplicitCaller = PasteManager.resolvedTargetProfile(
            bundleID: "com.google.Chrome",
            windowTitle: "GitHub - Google Chrome",
            browserURL: "https://github.com/org/repo",
            deliveryTarget: wordTarget
        )
        XCTAssertEqual(resolvedExplicitCaller.kind, .unknown)
        XCTAssertFalse(resolvedExplicitCaller.bypassesAXValueInsertion)
    }

    func testSyntheticDirectTypingEventSourcePermitsLocalInputWithoutSuppression() throws {
        let source = try XCTUnwrap(PasteManager.syntheticDirectTypingEventSource())
        XCTAssertEqual(source.localEventsSuppressionInterval, 0, accuracy: 0.0001)
        let filter = source.getLocalEventsFilterDuringSuppressionState(.eventSuppressionStateSuppressionInterval)
        XCTAssertTrue(filter.contains(.permitLocalMouseEvents))
        XCTAssertTrue(filter.contains(.permitLocalKeyboardEvents))
    }

    @MainActor
    func testOfficeRewriteWithTrailingNewlineDispatchesWhenMarkerMatchesAndBlocksWhenMarkerChanges() async throws {
        let resolved = DictationManager.resolvedSelection(
            liveText: "Quarterly results\n",
            liveRange: SelectionRange(location: 0, length: 18),
            fallbackText: nil,
            fallbackRange: nil
        )
        let expectedSelectedText = try XCTUnwrap(resolved.rawSelectedText)
        XCTAssertEqual(resolved.selectedText, "Quarterly results")
        XCTAssertEqual(expectedSelectedText, "Quarterly results\n")
        XCTAssertTrue(
            SelectionReplacementSafety.requiresLiveSelectionCheckBeforeKeyboardDispatch(
                targetKind: .microsoftOfficeApp,
                bypassesAXValueInsertion: true,
                isSelectionTransform: true,
                expectedSelectedText: expectedSelectedText
            )
        )

        let matchingProbe = DispatchProbe()
        let matchingManager = matchingProbe.manager()
        let dispatched = await matchingManager.simulateCmdV(
            expectedTargetApplication: nil,
            targetActivatedDuringDelivery: false,
            selectionRestoredDuringDelivery: false,
            preDispatchCheck: { [weak matchingProbe] in
                matchingProbe?.events.append("preDispatch")
                return SelectionReplacementSafety.liveSelectionMatches(
                    liveSelectedText: "Quarterly results\n",
                    expectedSelectedText: expectedSelectedText,
                    selectionIdentityMatches: true
                )
            }
        )
        XCTAssertTrue(dispatched)
        XCTAssertTrue(matchingProbe.events.contains("post"))

        let blockedProbe = DispatchProbe()
        let blockedManager = blockedProbe.manager()
        let blocked = await blockedManager.simulateCmdV(
            expectedTargetApplication: nil,
            targetActivatedDuringDelivery: false,
            selectionRestoredDuringDelivery: false,
            preDispatchCheck: { [weak blockedProbe] in
                blockedProbe?.events.append("preDispatch")
                return SelectionReplacementSafety.liveSelectionMatches(
                    liveSelectedText: "Quarterly results\n",
                    expectedSelectedText: expectedSelectedText,
                    selectionIdentityMatches: false
                )
            }
        )
        XCTAssertFalse(blocked)
        XCTAssertFalse(blockedProbe.events.contains("post"))
        XCTAssertEqual(blockedManager.lastDeliveryFailure, .destinationChanged)
        XCTAssertEqual(
            SelectionReplacementSafety.postEditAction(
                targetKind: .microsoftOfficeApp,
                bypassesAXValueInsertion: true,
                liveFocusedFieldMatchesTarget: true,
                liveSelectedText: nil,
                originalText: expectedSelectedText,
                replacedText: "Q3 results"
            ),
            .copyOriginal
        )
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
    func testCopyPlainTextPreservesLiteralMarkdownLinksAndTrailingNewline() throws {
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }

        let original = "See [report](https://example.com)\n"
        let manager = PasteManager(pasteboard: pasteboard)
        XCTAssertTrue(manager.copyPlainText(original))

        let item = try XCTUnwrap(pasteboard.pasteboardItems?.first)
        XCTAssertNil(item.data(forType: .html))
        XCTAssertNil(item.data(forType: .rtf))
        XCTAssertEqual(pasteboard.string(forType: .string), original)
        XCTAssertEqual(item.string(forType: .string), original)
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

    func testAXMessagingTimeoutAndWalkBudgetConstants() {
        XCTAssertEqual(PasteManager.deliveryTargetMessagingTimeout, 0.025, accuracy: 0.0001)
        XCTAssertGreaterThan(PasteManager.accessibilityMessagingTimeout, 0)
        XCTAssertLessThanOrEqual(PasteManager.accessibilityMessagingTimeout, 0.15)
        XCTAssertGreaterThan(PasteManager.accessibilityTreeWalkBudget, .zero)
    }

    @MainActor
    func testPasteboardSnapshotCapturesAndRestoresUnderCap() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let first = NSPasteboardItem()
        first.setString("first item", forType: .string)
        let second = NSPasteboardItem()
        second.setData(Data("<p>second</p>".utf8), forType: .html)
        board.clearContents()
        XCTAssertTrue(board.writeObjects([first, second]))

        let manager = PasteManager(pasteboard: board, maxPasteboardSnapshotBytes: 4096)
        let snapshot = try XCTUnwrap(manager.snapshotPasteboard(board))
        XCTAssertEqual(snapshot.items.count, 2)

        board.clearContents()
        board.setString("transient", forType: .string)
        manager.restorePasteboard(board, snapshot: snapshot)

        let restored = board.pasteboardItems ?? []
        XCTAssertEqual(restored.count, 2)
        XCTAssertEqual(restored[0].string(forType: .string), "first item")
        XCTAssertEqual(restored[1].string(forType: .html), "<p>second</p>")
    }

    @MainActor
    func testPasteboardSnapshotAcceptsChromiumAndRemoteClipboardMarkers() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let item = NSPasteboardItem()
        item.setString("copied in an Electron app", forType: .string)
        item.setData(Data([0x01, 0x02, 0x03]), forType: .init("org.chromium.internal.source-rfh-token"))
        item.setData(Data([0x04]), forType: .init("org.chromium.web-custom-data"))
        item.setString("com.t3tools.t3code", forType: .init("org.nspasteboard.source"))
        item.setData(Data([0x31]), forType: .init("com.apple.is-remote-clipboard"))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([item]))

        let manager = PasteManager(pasteboard: board, maxPasteboardSnapshotBytes: 4096)
        guard case .captured(let snapshot) = manager.snapshotPasteboardOutcome(board) else {
            return XCTFail("Chromium/remote clipboard markers must not block clipboard preservation")
        }
        // Large per-site custom data is left out rather than read synchronously.
        XCTAssertNil(snapshot.items.first?[.init("org.chromium.web-custom-data")])
        XCTAssertEqual(snapshot.items.first?[.init("org.chromium.internal.source-rfh-token")], Data([0x01, 0x02, 0x03]))
        board.clearContents()
        manager.restorePasteboard(board, snapshot: snapshot)
        XCTAssertEqual(board.pasteboardItems?.first?.string(forType: .string), "copied in an Electron app")
    }

    @MainActor
    func testPasteboardSnapshotAllowsEmptyClipboard() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }
        board.clearContents()

        let manager = PasteManager(pasteboard: board)
        let snapshot = try XCTUnwrap(manager.snapshotPasteboard(board))
        XCTAssertTrue(snapshot.items.isEmpty)
    }

    @MainActor
    func testPasteboardSnapshotReturnsNilWhenByteCapExceeded() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        board.clearContents()
        board.setString(String(repeating: "a", count: 64), forType: .string)
        let smallCapManager = PasteManager(pasteboard: board, maxPasteboardSnapshotBytes: 32)
        XCTAssertNil(smallCapManager.snapshotPasteboard(board))

        // Sum across multiple items exceeding cap must also return nil.
        let item1 = NSPasteboardItem()
        item1.setData(Data(repeating: 0x41, count: 20), forType: .string)
        let item2 = NSPasteboardItem()
        item2.setData(Data(repeating: 0x42, count: 20), forType: .string)
        board.clearContents()
        XCTAssertTrue(board.writeObjects([item1, item2]))
        XCTAssertNil(smallCapManager.snapshotPasteboard(board))
    }

    @MainActor
    func testPasteboardSnapshotReturnsNilWhenItemOrTypeCountExceedsCap() {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let items = (0..<4).map { idx -> NSPasteboardItem in
            let item = NSPasteboardItem()
            item.setString("item \(idx)", forType: .string)
            return item
        }
        board.clearContents()
        XCTAssertTrue(board.writeObjects(items))

        let itemCapManager = PasteManager(
            pasteboard: board,
            maxPasteboardSnapshotItems: 3
        )
        XCTAssertNil(itemCapManager.snapshotPasteboard(board))

        let multiTypeItem = NSPasteboardItem()
        let allowedTypes: [NSPasteboard.PasteboardType] = [
            .string,
            NSPasteboard.PasteboardType("public.plain-text"),
            .html,
            .rtf,
        ]
        for (idx, type) in allowedTypes.enumerated() {
            XCTAssertTrue(multiTypeItem.setData(Data("v\(idx)".utf8), forType: type))
        }
        board.clearContents()
        XCTAssertTrue(board.writeObjects([multiTypeItem]))

        let typeCapManager = PasteManager(
            pasteboard: board,
            maxPasteboardTypesPerItem: 3
        )
        XCTAssertEqual(typeCapManager.snapshotPasteboardOutcome(board), .skipped(.typeCountExceeded))
    }

    @MainActor
    func testPasteboardSnapshotSkipsLazyImageAndBinaryProvidersWithoutMaterializing() {
        final class FailingLazyProvider: NSObject, NSPasteboardItemDataProvider {
            var invokedTypes: [NSPasteboard.PasteboardType] = []

            func pasteboard(
                _ pasteboard: NSPasteboard?,
                item: NSPasteboardItem,
                provideDataForType type: NSPasteboard.PasteboardType
            ) {
                invokedTypes.append(type)
                item.setData(Data(repeating: 0xAA, count: 16 * 1024 * 1024), forType: type)
            }
        }

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let manager = PasteManager(pasteboard: board)
        let blockedTypes: [NSPasteboard.PasteboardType] = [
            .png,
            .tiff,
            .pdf,
            NSPasteboard.PasteboardType("public.data"),
            NSPasteboard.PasteboardType("com.figma.clipboard"),
        ]

        for blockedType in blockedTypes {
            let provider = FailingLazyProvider()
            let item = NSPasteboardItem()
            XCTAssertTrue(item.setDataProvider(provider, forTypes: [blockedType]))
            board.clearContents()
            XCTAssertTrue(board.writeObjects([item]))

            let outcome = manager.snapshotPasteboardOutcome(board)
            XCTAssertEqual(
                outcome,
                .skipped(.unsupportedOrHeavyType(blockedType.rawValue)),
                "Expected \(blockedType.rawValue) to be skipped pre-materialization"
            )
            XCTAssertTrue(
                provider.invokedTypes.isEmpty,
                "Lazy provider for \(blockedType.rawValue) must never be invoked"
            )
        }
    }

    @MainActor
    func testPasteboardSnapshotSkipsLegacyDynamicFilePromise() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        // AppKit converts legacy NSFilesPromisePboardType ("Apple files promise
        // pasteboard type") into a dynamic UTI (`dyn.*`) on NSPasteboardItem.
        let legacyType = NSPasteboard.PasteboardType("Apple files promise pasteboard type")
        board.clearContents()
        board.declareTypes([legacyType], owner: nil)
        XCTAssertTrue(board.setPropertyList(["png"], forType: legacyType))

        let item = try XCTUnwrap(board.pasteboardItems?.first)
        XCTAssertTrue(item.types.contains(where: { $0.rawValue.hasPrefix("dyn.") }))

        let manager = PasteManager(pasteboard: board)
        let outcome = manager.snapshotPasteboardOutcome(board)
        guard case .skipped(.unsupportedOrHeavyType(let rawType)) = outcome else {
            return XCTFail("Expected legacy dynamic file promise to be skipped, got \(outcome)")
        }
        XCTAssertTrue(rawType.hasPrefix("dyn."))
        XCTAssertNil(outcome.snapshot)
    }

    @MainActor
    func testPasteboardSnapshotSkipsDeferredFilePromises() {
        final class NonMaterializingPromiseDelegate: NSObject, NSFilePromiseProviderDelegate {
            func filePromiseProvider(
                _ filePromiseProvider: NSFilePromiseProvider,
                fileNameForType fileType: String
            ) -> String {
                "promise.png"
            }

            func filePromiseProvider(
                _ filePromiseProvider: NSFilePromiseProvider,
                writePromiseTo url: URL,
                completionHandler: @escaping (Error?) -> Void
            ) {
                XCTFail("Deferred file promise should not be materialized during snapshot")
                completionHandler(nil)
            }
        }

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let manager = PasteManager(pasteboard: board)
        let promiseNamedTypes = Array(PasteManager.deferredPromisePasteboardTypes) + [
            NSPasteboard.PasteboardType("com.example.custom-promise-type"),
        ]
        for promiseType in promiseNamedTypes {
            let item = NSPasteboardItem()
            XCTAssertTrue(item.setString("fallback label", forType: .string))
            XCTAssertTrue(
                item.setData(Data(), forType: promiseType),
                "Expected valid UTI for deferred promise type \(promiseType.rawValue)"
            )
            board.clearContents()
            XCTAssertTrue(board.writeObjects([item]))
            XCTAssertEqual(
                manager.snapshotPasteboardOutcome(board),
                .skipped(.deferredFilePromise),
                "Promise type \(promiseType.rawValue) should skip snapshot as deferredFilePromise"
            )
        }

        let delegate = NonMaterializingPromiseDelegate()
        let provider = NSFilePromiseProvider(fileType: "public.png", delegate: delegate)
        board.clearContents()
        XCTAssertTrue(board.writeObjects([provider]))
        XCTAssertEqual(
            manager.snapshotPasteboardOutcome(board),
            .skipped(.deferredFilePromise),
            "NSFilePromiseProvider should skip snapshot without writing promise"
        )
    }

    @MainActor
    func testPasteboardSnapshotReturnsReadFailedWhenAdvertisedRepresentationYieldsNil() {
        final class EmptyHTMLProvider: NSObject, NSPasteboardItemDataProvider {
            var invocationCount = 0

            func pasteboard(
                _ pasteboard: NSPasteboard?,
                item: NSPasteboardItem,
                provideDataForType type: NSPasteboard.PasteboardType
            ) {
                invocationCount += 1
                // Intentionally provide nothing so data(forType:) returns nil.
            }
        }

        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        let provider = EmptyHTMLProvider()
        let item = NSPasteboardItem()
        XCTAssertTrue(item.setString("keep me", forType: .string))
        XCTAssertTrue(item.setDataProvider(provider, forTypes: [.html]))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([item]))

        let manager = PasteManager(pasteboard: board)
        XCTAssertEqual(manager.snapshotPasteboardOutcome(board), .readFailed)
        XCTAssertEqual(provider.invocationCount, 1)
        XCTAssertNil(manager.snapshotPasteboard(board))
    }

    @MainActor
    func testPasteboardWriteFailureRestoresSnapshot() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        board.clearContents()
        XCTAssertTrue(board.setString("original clipboard", forType: .string))

        let manager = PasteManager(pasteboard: board)
        manager.pasteboardStringWriter = { _, _ in false }

        XCTAssertEqual(
            manager.preparePasteboardForPaste(text: "dictated", restoreClipboard: true),
            .writeFailed
        )
        XCTAssertEqual(board.string(forType: .string), "original clipboard")

        let snapshot = try XCTUnwrap(manager.snapshotPasteboard(board))
        XCTAssertFalse(
            manager.copyRecoveryIfStillOwned(
                text: "dictated",
                expectedChangeCount: board.changeCount,
                pasteboard: board,
                fallbackSnapshot: snapshot
            )
        )
        XCTAssertEqual(board.string(forType: .string), "original clipboard")

        let staleChangeCount = board.changeCount
        board.clearContents()
        XCTAssertTrue(board.setString("newer user copy", forType: .string))
        XCTAssertFalse(
            manager.copyRecoveryIfStillOwned(
                text: "dictated",
                expectedChangeCount: staleChangeCount,
                pasteboard: board,
                fallbackSnapshot: snapshot
            )
        )
        XCTAssertEqual(board.string(forType: .string), "newer user copy")

        board.clearContents()
        XCTAssertTrue(board.setString("original clipboard", forType: .string))
        manager.pasteboardStringWriter = { pb, _ in
            pb.clearContents()
            pb.setString("concurrent user copy", forType: .string)
            return false
        }
        XCTAssertEqual(
            manager.preparePasteboardForPaste(text: "dictated", restoreClipboard: true),
            .writeFailed
        )
        XCTAssertEqual(board.string(forType: .string), "concurrent user copy")

        board.clearContents()
        XCTAssertTrue(board.setString("original clipboard", forType: .string))
        let recoverySnapshot = try XCTUnwrap(manager.snapshotPasteboard(board))
        manager.pasteboardStringWriter = { pb, _ in
            pb.clearContents()
            pb.setString("concurrent recovery copy", forType: .string)
            return false
        }
        XCTAssertFalse(
            manager.copyRecoveryIfStillOwned(
                text: "dictated",
                expectedChangeCount: board.changeCount,
                pasteboard: board,
                fallbackSnapshot: recoverySnapshot
            )
        )
        XCTAssertEqual(board.string(forType: .string), "concurrent recovery copy")
    }

    func testRestoreSelectionRangeTriesFocusedFirstAndStopsIncrementally() {
        let now = ContinuousClock.now
        let futureDeadline = now + .seconds(10)

        var childrenQueries = 0
        var parentQueries = 0
        var windowQueries = 0
        let focusedSucceeded = PasteManager.restoreSelectionRangeIncrementally(
            focusedNode: "focused",
            now: { now },
            deadline: futureDeadline,
            isDirectTextInput: { _ in true },
            childrenOf: { _ in childrenQueries += 1; return ["child"] },
            parentOf: { _ in parentQueries += 1; return "parent" },
            windows: { windowQueries += 1; return ["win"] },
            tryRestore: { $0 == "focused" }
        )
        XCTAssertTrue(focusedSucceeded)
        XCTAssertEqual(childrenQueries, 0)
        XCTAssertEqual(parentQueries, 0)
        XCTAssertEqual(windowQueries, 0)

        var queriedChildrenFor: [String] = []
        var incrementalParentQueries = 0
        let shallowChildSucceeded = PasteManager.restoreSelectionRangeIncrementally(
            focusedNode: "group",
            now: { now },
            deadline: futureDeadline,
            isDirectTextInput: { $0 == "input" || $0 == "deep" },
            childrenOf: { node in
                queriedChildrenFor.append(node)
                switch node {
                case "group": return ["label", "input"]
                case "label": return ["deep"]
                default: return []
                }
            },
            parentOf: { _ in incrementalParentQueries += 1; return "parentInput" },
            windows: { [] },
            tryRestore: { $0 == "input" }
        )
        XCTAssertTrue(shallowChildSucceeded)
        XCTAssertEqual(queriedChildrenFor, ["group"])
        XCTAssertEqual(incrementalParentQueries, 0)

        var tick = 0
        var deadlineSiblingChildrenQueries = 0
        let expiredResult = PasteManager.restoreSelectionRangeIncrementally(
            focusedNode: "focused",
            now: {
                tick += 1
                return tick <= 2 ? now : futureDeadline + .milliseconds(1)
            },
            deadline: futureDeadline,
            isDirectTextInput: { _ in true },
            childrenOf: { node in
                if node == "focused" { return ["c1", "c2"] }
                deadlineSiblingChildrenQueries += 1
                return []
            },
            parentOf: { _ in XCTFail("Should not walk parents after deadline"); return nil },
            windows: { [] },
            tryRestore: { _ in false }
        )
        XCTAssertFalse(expiredResult)
        XCTAssertEqual(deadlineSiblingChildrenQueries, 0)

        var visitedWindows: [String] = []
        let windowFallbackSucceeded = PasteManager.restoreSelectionRangeIncrementally(
            focusedNode: nil as String?,
            now: { now },
            deadline: futureDeadline,
            isDirectTextInput: { _ in true },
            childrenOf: { node in
                node == "win1" ? ["win1-input"] : []
            },
            parentOf: { _ in nil },
            windows: { ["win1", "win2"] },
            tryRestore: { node in
                visitedWindows.append(node)
                return node == "win1-input"
            }
        )
        XCTAssertTrue(windowFallbackSucceeded)
        XCTAssertEqual(visitedWindows, ["win1", "win1-input"])

        var expiredWindowQueries = 0
        let expiredWindowFallback = PasteManager.restoreSelectionRangeIncrementally(
            focusedNode: nil as String?,
            now: { futureDeadline },
            deadline: futureDeadline,
            isDirectTextInput: { _ in true },
            childrenOf: { _ in [] },
            parentOf: { _ in nil },
            windows: { expiredWindowQueries += 1; return ["win1"] },
            tryRestore: { _ in true }
        )
        XCTAssertFalse(expiredWindowFallback)
        XCTAssertEqual(expiredWindowQueries, 0)
    }

    @MainActor
    func testShortcutVirtualKeyCodeResolvesAcrossSystemLayouts() throws {
        let filter = [kTISPropertyInputSourceType as String: kTISTypeKeyboardLayout as String] as CFDictionary
        guard let rawList = TISCreateInputSourceList(filter, true)?.takeRetainedValue() as? [TISInputSource] else {
            return XCTFail("TISCreateInputSourceList returned nil")
        }

        var sourcesByID: [String: TISInputSource] = [:]
        for source in rawList {
            guard let idPtr = TISGetInputSourceProperty(source, kTISPropertyInputSourceID) else { continue }
            let id = Unmanaged<CFString>.fromOpaque(idPtr).takeUnretainedValue() as String
            sourcesByID[id] = source
        }

        let usSource = try XCTUnwrap(sourcesByID["com.apple.keylayout.US"])
        XCTAssertEqual(PasteManager.shortcutVirtualKeyCode(for: "v", inInputSource: usSource), CGKeyCode(kVK_ANSI_V))
        XCTAssertEqual(PasteManager.shortcutVirtualKeyCode(for: "c", inInputSource: usSource), CGKeyCode(kVK_ANSI_C))

        let dvorakSource = try XCTUnwrap(sourcesByID["com.apple.keylayout.Dvorak"])
        XCTAssertEqual(PasteManager.shortcutVirtualKeyCode(for: "v", inInputSource: dvorakSource), CGKeyCode(kVK_ANSI_Period))
        XCTAssertEqual(PasteManager.shortcutVirtualKeyCode(for: "c", inInputSource: dvorakSource), CGKeyCode(kVK_ANSI_I))

        if let dvorakCmdQwerty = sourcesByID["com.apple.keylayout.DVORAK-QWERTYCMD"] {
            XCTAssertEqual(PasteManager.shortcutVirtualKeyCode(for: "v", inInputSource: dvorakCmdQwerty), CGKeyCode(kVK_ANSI_V))
            XCTAssertEqual(PasteManager.shortcutVirtualKeyCode(for: "c", inInputSource: dvorakCmdQwerty), CGKeyCode(kVK_ANSI_C))
        }
        if let dvorakLeft = sourcesByID["com.apple.keylayout.Dvorak-Left"] {
            XCTAssertEqual(PasteManager.shortcutVirtualKeyCode(for: "v", inInputSource: dvorakLeft), 9)
            XCTAssertEqual(PasteManager.shortcutVirtualKeyCode(for: "c", inInputSource: dvorakLeft), 2)
        }
        if let dvorakRight = sourcesByID["com.apple.keylayout.Dvorak-Right"] {
            XCTAssertEqual(PasteManager.shortcutVirtualKeyCode(for: "v", inInputSource: dvorakRight), 43)
            XCTAssertEqual(PasteManager.shortcutVirtualKeyCode(for: "c", inInputSource: dvorakRight), 37)
        }
        if let turkishStandard = sourcesByID["com.apple.keylayout.Turkish-Standard"] {
            XCTAssertEqual(PasteManager.shortcutVirtualKeyCode(for: "v", inInputSource: turkishStandard), 8)
            XCTAssertEqual(PasteManager.shortcutVirtualKeyCode(for: "c", inInputSource: turkishStandard), 9)
        }
        if let russian = sourcesByID["com.apple.keylayout.Russian"] {
            XCTAssertEqual(PasteManager.shortcutVirtualKeyCode(for: "v", inInputSource: russian), CGKeyCode(kVK_ANSI_V))
            XCTAssertEqual(PasteManager.shortcutVirtualKeyCode(for: "c", inInputSource: russian), CGKeyCode(kVK_ANSI_C))
        }
        if let turkmen = sourcesByID["com.apple.keylayout.Turkmen"] {
            XCTAssertNil(PasteManager.shortcutVirtualKeyCode(for: "v", inInputSource: turkmen))
            XCTAssertNil(PasteManager.shortcutVirtualKeyCode(for: "c", inInputSource: turkmen))
        }
        if let usInternational = sourcesByID["com.apple.keylayout.USInternational-PC"] {
            XCTAssertEqual(PasteManager.shortcutVirtualKeyCode(for: "v", inInputSource: usInternational), CGKeyCode(kVK_ANSI_V))
            XCTAssertEqual(PasteManager.shortcutVirtualKeyCode(for: "c", inInputSource: usInternational), CGKeyCode(kVK_ANSI_C))
        }
    }

    @MainActor
    func testShortcutVirtualKeyCodeRespectsMainThreadGuardAndInvalidLayoutData() {
        XCTAssertEqual(
            PasteManager.shortcutVirtualKeyCode(for: "v", fallback: CGKeyCode(kVK_ANSI_V), isMainThread: false),
            CGKeyCode(kVK_ANSI_V)
        )
        XCTAssertEqual(
            PasteManager.shortcutVirtualKeyCode(for: "c", fallback: CGKeyCode(kVK_ANSI_C), isMainThread: false),
            CGKeyCode(kVK_ANSI_C)
        )

        let truncatedData = Data([0, 1, 2]) as CFData
        XCTAssertNil(PasteManager.shortcutVirtualKeyCode(for: "v", inLayoutData: truncatedData))
    }

    @MainActor
    func testAccessibilityWriteRefusesWholeValueOverwriteWhenValueReadIsUnreliable() {
        let manager = PasteManager()
        var writes: [String] = []
        manager.accessibilityWriteHooks = .init(
            isSettable: { _, attribute in
                attribute == kAXValueAttribute as String
            },
            set: { _, attribute in
                writes.append(attribute)
                return .success
            }
        )

        let refusedWholeValue = manager.attemptAccessibilityWrite(
            "hello",
            into: AXUIElementCreateSystemWide(),
            fieldValue: "",
            fieldSelectedRange: nil,
            hasReliableValue: false
        )
        XCTAssertFalse(refusedWholeValue)
        XCTAssertEqual(writes, [])

        var selectedTextWrites: [String] = []
        manager.accessibilityWriteHooks = .init(
            isSettable: { _, attribute in
                attribute == kAXSelectedTextAttribute as String
            },
            set: { _, attribute in
                selectedTextWrites.append(attribute)
                return .success
            }
        )

        let allowedSelectedText = manager.attemptAccessibilityWrite(
            "hello",
            into: AXUIElementCreateSystemWide(),
            fieldValue: "",
            fieldSelectedRange: nil,
            hasReliableValue: false
        )
        XCTAssertTrue(allowedSelectedText)
        XCTAssertEqual(selectedTextWrites, [kAXSelectedTextAttribute as String])
    }

    func testDirectTypingTextPreservingLinksKeepsURLsAndPassesPlainTextThrough() {
        XCTAssertEqual(
            PasteManager.directTypingTextPreservingLinks(from: "See [project docs](https://example.com/docs) today"),
            "See project docs (https://example.com/docs) today"
        )
        XCTAssertEqual(
            PasteManager.directTypingTextPreservingLinks(from: "Visit [https://example.com](https://example.com)"),
            "Visit https://example.com"
        )
        XCTAssertEqual(
            PasteManager.directTypingTextPreservingLinks(from: "Plain text without links"),
            "Plain text without links"
        )
        XCTAssertEqual(
            PasteManager.directTypingTextPreservingLinks(from: "Hi Elona.\n\n\(EmailSignatureSupport.footerMarkdown)"),
            "Hi Elona.\n\nSent with Resonant"
        )
        XCTAssertEqual(
            PasteManager.directTypingTextPreservingLinks(
                from: "See [docs](https://example.com/onresonant.com?utm_source=resonant_email_signature) here"
            ),
            "See docs (https://example.com/onresonant.com?utm_source=resonant_email_signature) here"
        )
        XCTAssertEqual(
            PasteManager.directTypingTextPreservingLinks(
                from: "Visit [our site](\(EmailSignatureSupport.footerURLString))"
            ),
            "Visit our site (\(EmailSignatureSupport.footerURLString))"
        )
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
